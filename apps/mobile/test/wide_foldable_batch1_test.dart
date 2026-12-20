import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/breakpoints.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/system_gestures.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/state/ui_prefs.dart';
import 'package:kiteon_mobile/ui/backend_capability_card.dart';
import 'package:kiteon_mobile/ui/conversation_composer.dart';
import 'package:kiteon_mobile/ui/host_switcher_sheet.dart';
import 'package:kiteon_mobile/ui/kiteon_app.dart';
import 'package:kiteon_mobile/ui/session_controls_sheet.dart';
import 'package:kiteon_mobile/ui/usage_quick_sheet.dart';
import 'package:kiteon_mobile/ui/wide_layout_widgets.dart';

class _FakeWideClient extends KiteonClient {
  _FakeWideClient(super.options);

  bool _connected = false;
  final StreamController<EventRecord> _ev =
      StreamController<EventRecord>.broadcast();
  final StreamController<SyncBatch> _sync =
      StreamController<SyncBatch>.broadcast();
  final StreamController<ThreadSummary> _upd =
      StreamController<ThreadSummary>.broadcast();
  final StreamController<String> _del = StreamController<String>.broadcast();
  final StreamController<WorkspaceDirectorySnapshot> _wsUpd =
      StreamController<WorkspaceDirectorySnapshot>.broadcast();
  final StreamController<KiteonConnectionState> _st =
      StreamController<KiteonConnectionState>.broadcast();

  final List<ThreadSummary> _threads = const [
    ThreadSummary(
      threadId: 'th_wide_1',
      title: 'Tab Alpha',
      cwd: '/repo/kiteon',
      activeSegmentId: 'seg_1',
      activeEngineId: 'claude',
      status: 'idle',
      latestSeq: 5,
      createdAt: 1763000000000,
      updatedAt: 1763000200000,
      projectId: 'proj_1',
      projectName: 'Kiteon',
      workspaceId: 'ws_1',
      workspaceTitle: 'main',
      workspaceKind: 'directory',
      branch: 'main',
    ),
    ThreadSummary(
      threadId: 'th_wide_2',
      title: 'Tab Beta',
      cwd: '/repo/kiteon',
      activeSegmentId: 'seg_2',
      activeEngineId: 'codex',
      status: 'idle',
      latestSeq: 2,
      createdAt: 1763000000000,
      updatedAt: 1763000100000,
      projectId: 'proj_1',
      projectName: 'Kiteon',
      workspaceId: 'ws_1',
      workspaceTitle: 'main',
      workspaceKind: 'directory',
      branch: 'main',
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
  Stream<WorkspaceDirectorySnapshot> get workspaceUpdates => _wsUpd.stream;
  @override
  Stream<KiteonConnectionState> get connectionStates => _st.stream;
  @override
  bool get isConnected => _connected;

  @override
  Future<ServerReadyInfo> connect() async {
    _connected = true;
    _st.add(KiteonConnectionState.connected);
    return const ServerReadyInfo(
      daemonId: 'd_wide',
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
  Future<List<ThreadSummary>> listThreads() async => List.unmodifiable(_threads);

  @override
  Future<WorkspaceDirectorySnapshot> listWorkspaces() async =>
      const WorkspaceDirectorySnapshot(
        supported: true,
        projects: [
          ProjectDescriptor(
            projectId: 'proj_1',
            name: 'Kiteon',
            rootPath: '/repo/kiteon',
            kind: 'git',
          ),
        ],
        workspaces: [
          WorkspaceDescriptor(
            workspaceId: 'ws_1',
            title: 'main',
            cwd: '/repo/kiteon',
            projectId: 'proj_1',
            projectName: 'Kiteon',
            kind: 'directory',
            branch: 'main',
          ),
        ],
      );

  @override
  Future<BackendCapabilitiesSnapshot?> getCapabilities() async {
    const ok = CapabilityItemStatus(level: CapabilitySupportLevel.native);
    return const BackendCapabilitiesSnapshot(
      schemaVersion: 1,
      backendId: 'paseo',
      displayName: 'Paseo Desktop Bridge',
      continuityMode: BackendContinuityMode.liveDesktop,
      protocolSummary: 'Loopback WS',
      deleteSemantics: ThreadDeleteSemantics.archive,
      capabilities: BackendCapabilitiesMap(
        compliantAccess: ok,
        sessionCrud: ok,
        turnStreaming: ok,
        losslessSync: ok,
        liveDesktopContinuity: ok,
        processTransparency: ok,
        structuredDiff: ok,
        permissionApproval: ok,
        runtimeControls: ok,
        imageAttachments: ok,
        historyPagination: ok,
        commandsAndContext: ok,
        workspaceHierarchy: ok,
        crossEngineHandoff: ok,
        providerUsage: ok,
      ),
    );
  }

  @override
  Future<UsageReportSnapshot> getUsage({bool forceRefresh = false}) async {
    return const UsageReportSnapshot(
      fetchedAt: 1763000200000,
      source: 'test',
      providers: [
        UsageProviderReport(
          id: 'p_claude',
          providerId: 'claude',
          displayName: 'Claude',
          status: 'available',
          planLabel: 'Max',
          fetchedAt: 1763000200000,
          windows: [
            UsageWindowMetric(id: '5h', label: '5h', remainingPercent: 82),
          ],
        ),
        UsageProviderReport(
          id: 'p_codex',
          providerId: 'codex',
          displayName: 'Codex',
          status: 'available',
          planLabel: 'Plus',
          fetchedAt: 1763000200000,
          windows: [
            UsageWindowMetric(id: '1d', label: 'Daily', remainingPercent: 64),
          ],
        ),
      ],
      localSummary: UsageLocalSummary(
        totalThreads: 2,
        activeThreads: 0,
        byEngine: {'claude': 1, 'codex': 1},
      ),
    );
  }

  @override
  Future<SyncBatch> subscribeThread(
    String threadId, {
    int afterSeq = 0,
    String? syncEpoch,
  }) async {
    final t = _threads.firstWhere((x) => x.threadId == threadId);
    final events = threadId == 'th_wide_1'
        ? const <EventRecord>[
            EventRecord(
              seq: 1,
              ts: 1763000100000,
              threadId: 'th_wide_1',
              segmentId: 'seg_1',
              kind: 'user_message',
              payload: {'text': 'Show prose and a wide table'},
            ),
            EventRecord(
              seq: 2,
              ts: 1763000101000,
              threadId: 'th_wide_1',
              segmentId: 'seg_1',
              kind: 'message_chunk',
              payload: {'text': 'Short prose summary only.'},
            ),
            EventRecord(
              seq: 3,
              ts: 1763000102000,
              threadId: 'th_wide_1',
              segmentId: 'seg_1',
              kind: 'user_message',
              payload: {'text': 'Compare columns'},
            ),
            EventRecord(
              seq: 4,
              ts: 1763000103000,
              threadId: 'th_wide_1',
              segmentId: 'seg_1',
              kind: 'message_chunk',
              payload: {
                'text': '| Column Alpha Header | Column Beta Header | Column Gamma Header | Column Delta Header | Column Epsilon Header |\n'
                    '| --- | --- | --- | --- | --- |\n'
                    '| Long Value 111111 | Long Value 222222 | Long Value 333333 | Long Value 444444 | Long Value 555555 |',
              },
            ),
            EventRecord(
              seq: 5,
              ts: 1763000104000,
              threadId: 'th_wide_1',
              segmentId: 'seg_1',
              kind: 'turn_completed',
              payload: {'stopReason': 'end_turn'},
            ),
          ]
        : const <EventRecord>[
            EventRecord(
              seq: 1,
              ts: 1763000090000,
              threadId: 'th_wide_2',
              segmentId: 'seg_2',
              kind: 'user_message',
              payload: {'text': 'Beta thread'},
            ),
            EventRecord(
              seq: 2,
              ts: 1763000095000,
              threadId: 'th_wide_2',
              segmentId: 'seg_2',
              kind: 'message_chunk',
              payload: {'text': 'Beta reply'},
            ),
          ];
    final batch = SyncBatch(
      threadId: threadId,
      thread: t,
      segments: const [],
      events: events,
      latestSeq: t.latestSeq,
      pendingPermissions: const [],
      config: const SessionConfigSnapshot(
        currentModeId: 'code',
        currentModelId: 'anthropic/claude-sonnet-4',
        configOptions: [
          ConfigOption(
            id: 'mode',
            name: 'Mode',
            category: 'mode',
            currentValue: 'code',
            options: [
              ConfigOptionValue(value: 'code', name: 'Code'),
              ConfigOptionValue(value: 'architect', name: 'Architect'),
              ConfigOptionValue(value: 'ask', name: 'Ask'),
              ConfigOptionValue(value: 'yolo', name: 'Full Access'),
            ],
          ),
          ConfigOption(
            id: 'model',
            name: 'Model',
            category: 'model',
            currentValue: 'anthropic/claude-sonnet-4',
            options: [
              ConfigOptionValue(
                  value: 'anthropic/claude-sonnet-4', name: 'Claude Sonnet 4'),
              ConfigOptionValue(
                  value: 'anthropic/claude-opus-4', name: 'Claude Opus 4'),
              ConfigOptionValue(value: 'openai/gpt-5', name: 'GPT-5'),
              ConfigOptionValue(
                  value: 'google/gemini-2.5-pro', name: 'Gemini 2.5 Pro'),
            ],
          ),
        ],
      ),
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

Future<void> _pump(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 140));
}

Future<SessionController> _bootWideController() async {
  final kv = InMemoryKeyValueStore();
  final hostStore = HostStore(kv);
  final host = HostProfile(
    daemonId: 'd_wide',
    daemonName: 'Workstation',
    daemonIdentityPub: toBase64Url(randomBytes(32)),
    url: 'ws://127.0.0.1:8787/ws',
    addedAt: 1,
  );
  final host2 = HostProfile(
    daemonId: 'd_wide_2',
    daemonName: 'Lab Box',
    daemonIdentityPub: toBase64Url(randomBytes(32)),
    url: 'ws://127.0.0.1:8788/ws',
    addedAt: 2,
  );
  await hostStore.saveHost(host);
  await hostStore.saveHost(host2);
  final ctrl = SessionController(
    hostStore: hostStore,
    clientFactory: (opts) => _FakeWideClient(opts),
  );
  await ctrl.initialize(autoConnect: false);
  await ctrl.connectSavedHost(host);
  return ctrl;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ADR 0009 Batch 1 — Pure geometry, prefs & system gesture exclusion', () {
    test('resolveVerticalHingeFromFeatures extracts vertical hinge and ignores horizontal features', () {
      final verticalHinge = resolveVerticalHingeFromFeatures(
        const [
          ui.DisplayFeature(
            bounds: Rect.fromLTRB(360, 0, 380, 780),
            type: ui.DisplayFeatureType.hinge,
            state: ui.DisplayFeatureState.postureFlat,
          ),
        ],
        const Size(740, 780),
      );
      expect(verticalHinge, isNotNull);
      expect(verticalHinge!.leftPaneWidth, equals(360));
      expect(verticalHinge.rightPaneStart, equals(380));
      expect(verticalHinge.gapWidth, equals(20));

      final horizontalFold = resolveVerticalHingeFromFeatures(
        const [
          ui.DisplayFeature(
            bounds: Rect.fromLTRB(0, 380, 740, 390),
            type: ui.DisplayFeatureType.fold,
            state: ui.DisplayFeatureState.postureHalfOpened,
          ),
        ],
        const Size(740, 780),
      );
      expect(horizontalFold, isNull);
    });

    test('SystemGestureExclusionBridge stays within Android 200dp cap and deduplicates payloads', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      SystemGestureExclusionBridge.resetCacheForTest();
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('dev.kiteon/gesture_exclusion'),
        (call) async {
          calls.add(call);
          return null;
        },
      );
      addTearDown(() {
        debugDefaultTargetPlatformOverride = null;
        SystemGestureExclusionBridge.resetCacheForTest();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          const MethodChannel('dev.kiteon/gesture_exclusion'),
          null,
        );
      });

      final rects = SystemGestureExclusionBridge.buildThumbEdgeExclusionRects(
        logicalSize: const Size(740, 780),
        devicePixelRatio: 2.0,
        leftEdge: true,
        rightEdge: true,
      );
      expect(rects.length, equals(2));
      expect(rects.first['left'], equals(0));
      expect(rects.first['bottom']! - rects.first['top']!, lessThanOrEqualTo(360));
      expect(rects.last['right'], equals(1480));

      await SystemGestureExclusionBridge.sync(
        logicalSize: const Size(740, 780),
        devicePixelRatio: 2.0,
        leftEdge: true,
        rightEdge: false,
      );
      await SystemGestureExclusionBridge.sync(
        logicalSize: const Size(740, 780),
        devicePixelRatio: 2.0,
        leftEdge: true,
        rightEdge: false,
      );
      expect(calls.length, equals(1));

      await SystemGestureExclusionBridge.clear();
      expect(calls.length, equals(2));
      expect((calls.last.arguments as Map)['rects'], isEmpty);
    });

    test('UiPrefsController persists and clamps dualPaneSidebarWidth', () async {
      final store = InMemoryBlobStore();
      final prefs = UiPrefsController(store);
      addTearDown(prefs.dispose);
      await prefs.load();
      expect(prefs.dualPaneSidebarWidth, isNull);

      await prefs.setDualPaneSidebarWidth(340.0);
      expect(prefs.dualPaneSidebarWidth, equals(340.0));

      final reloaded = UiPrefsController(store);
      addTearDown(reloaded.dispose);
      await reloaded.load();
      expect(reloaded.dualPaneSidebarWidth, equals(340.0));

      await reloaded.setDualPaneSidebarWidth(null);
      expect(reloaded.dualPaneSidebarWidth, isNull);
    });
  });

  group('ADR 0009 Batch 1 — Unfold transition, gestures, inline tabs & tiered width', () {
    testWidgets(
      'Unfolding from active narrow conversation auto-collapses sidebar; unfolding from Home shows dual-pane',
      (tester) async {
        final ctrl = await _bootWideController();
        final prefs = UiPrefsController(InMemoryBlobStore());
        addTearDown(() {
          ctrl.dispose();
          prefs.dispose();
        });

        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await ctrl.selectThread('th_wide_1');
        await tester.pumpWidget(KiteonApp(controller: ctrl, uiPrefs: prefs));
        await _pump(tester);
        expect(find.byKey(const Key('narrow_conversation_pane')), findsOneWidget);

        // Unfold directly to 760x780 -> sidebar auto-collapses for full-width conversation
        tester.view.physicalSize = const Size(760, 780);
        await _pump(tester);
        expect(find.byKey(const Key('wide_dual_pane_shell')), findsOneWidget);
        expect(find.byKey(const Key('toggle_pane_expanded_btn')), findsOneWidget);
        expect(find.byKey(const Key('wide_sidebar_resize_divider')), findsNothing);

        // Inline Row-2 Workspace Tab strip is visible at wide conversation width
        expect(find.byKey(const Key('workspace_inline_tab_bar')), findsOneWidget);
        expect(find.byKey(const Key('inline_workspace_tab_th_wide_1')), findsOneWidget);
        expect(find.byKey(const Key('inline_workspace_tab_th_wide_2')), findsOneWidget);

        // One-tap switching to sibling tab directly on Row 2
        await tester.tap(find.byKey(const Key('inline_workspace_tab_th_wide_2')));
        await _pump(tester);
        expect(ctrl.selectedThreadId, equals('th_wide_2'));

        // Fold back, return to Task Home (no open thread), then unfold -> dual-pane open!
        tester.view.physicalSize = const Size(390, 844);
        await _pump(tester);
        await ctrl.selectThread(null);
        await _pump(tester);
        expect(find.byKey(const Key('narrow_thread_list')), findsOneWidget);

        tester.view.physicalSize = const Size(760, 780);
        await _pump(tester);
        expect(find.byKey(const Key('wide_sidebar_resize_divider')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Dragging collapsed handle expands sidebar; dragging divider resizes, double-tap resets, and flick collapses',
      (tester) async {
        final ctrl = await _bootWideController();
        final prefs = UiPrefsController(
          InMemoryBlobStore(),
          initialDualPaneCollapsed: true,
        );
        addTearDown(() {
          ctrl.dispose();
          prefs.dispose();
        });

        tester.view.physicalSize = const Size(800, 780);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await ctrl.selectThread('th_wide_1');
        await tester.pumpWidget(KiteonApp(controller: ctrl, uiPrefs: prefs));
        await _pump(tester);
        expect(find.byKey(const Key('toggle_pane_expanded_btn')), findsOneWidget);

        // Pull-right drag on collapsed handle expands sidebar
        await tester.drag(
          find.byKey(const Key('toggle_pane_expanded_btn')),
          const Offset(80, 0),
        );
        await _pump(tester);
        expect(find.byKey(const Key('wide_sidebar_resize_divider')), findsOneWidget);

        // Drag divider right to widen sidebar and persist width
        await tester.drag(
          find.byKey(const Key('wide_sidebar_resize_divider')),
          const Offset(70, 0),
        );
        await _pump(tester);
        expect(prefs.dualPaneSidebarWidth, isNotNull);
        expect(prefs.dualPaneSidebarWidth!, greaterThan(300.0));

        // Double-tap divider resets custom width to responsive default
        final dividerCenter =
            tester.getCenter(find.byKey(const Key('wide_sidebar_resize_divider')));
        await tester.tapAt(dividerCenter);
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tapAt(dividerCenter);
        await _pump(tester);
        expect(prefs.dualPaneSidebarWidth, isNull);

        // Drag divider far left (< 168dp) snaps-collapses sidebar
        await tester.drag(
          find.byKey(const Key('wide_sidebar_resize_divider')),
          const Offset(-200, 0),
        );
        await _pump(tester);
        expect(find.byKey(const Key('toggle_pane_expanded_btn')), findsOneWidget);

        // Tapping Home Search while collapsed auto-expands sidebar so search field is visible
        await tester.tap(find.byKey(const Key('home_search_toggle_btn')));
        await _pump(tester);
        expect(find.byKey(const Key('task_search_field')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Ultra-wide (> 820dp) caps pure-prose replies & composer at 760dp while keeping Markdown tables full width',
      (tester) async {
        final ctrl = await _bootWideController();
        final prefs = UiPrefsController(
          InMemoryBlobStore(),
          initialDualPaneCollapsed: true,
        );
        addTearDown(() {
          ctrl.dispose();
          prefs.dispose();
        });

        tester.view.physicalSize = const Size(1120, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await ctrl.selectThread('th_wide_1');
        await tester.pumpWidget(KiteonApp(controller: ctrl, uiPrefs: prefs));
        await _pump(tester);

        // Composer bubble is centered and capped <= 760dp on ultra-wide display
        final composerSize =
            tester.getSize(find.byKey(const Key('composer_bubble')));
        expect(composerSize.width,
            lessThanOrEqualTo(kiteonReadingProseMaxWidth + 1.0));

        // Prose-only turn stays capped <= 760dp; wide table turn expands past 760dp!
        final proseBox = tester.getRect(
          find.textContaining('Short prose summary only.', findRichText: true),
        );
        final tableRender = tester.getSize(find.byType(Table).first);
        expect(proseBox.width,
            lessThanOrEqualTo(kiteonReadingProseMaxWidth + 1.0));
        expect(tableRender.width, greaterThan(kiteonReadingProseMaxWidth));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('Ctrl+Enter inside UnifiedComposerBar triggers send/queue directly',
        (tester) async {
      final textCtrl = TextEditingController(text: 'Ship foldable layout');
      final focus = FocusNode();
      var sendCount = 0;
      var queueCount = 0;
      addTearDown(() {
        textCtrl.dispose();
        focus.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: buildKiteonTheme(),
          home: Scaffold(
            body: UnifiedComposerBar(
              controller: textCtrl,
              focusNode: focus,
              strings: const KiteonStrings(false),
              connected: true,
              running: false,
              sending: false,
              hasAttachments: false,
              canQueue: true,
              statusColor: Colors.teal,
              onSend: () => sendCount++,
              onQueue: () => queueCount++,
              onStop: () {},
              onAddTap: () {},
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('prompt_input_field')));
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();

      expect(sendCount, equals(1));
      expect(queueCount, equals(0));
    });
  });

  group('ADR 0009 Batch 1 — Two-column guttered modals on wide/foldable viewports', () {
    testWidgets(
      'Usage, Host Switcher, Mode/Model Controls, and Backend Capabilities lay out in 2 columns at 760dp with simulated hinge',
      (tester) async {
        final ctrl = await _bootWideController();
        addTearDown(ctrl.dispose);

        tester.view.physicalSize = const Size(760, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await ctrl.selectThread('th_wide_1');

        late BuildContext rootCtx;
        await tester.pumpWidget(
          MaterialApp(
            theme: buildKiteonTheme(),
            home: MediaQuery(
              data: const MediaQueryData(
                size: Size(760, 820),
                displayFeatures: [
                  ui.DisplayFeature(
                    bounds: Rect.fromLTRB(376, 0, 384, 820),
                    type: ui.DisplayFeatureType.fold,
                    state: ui.DisplayFeatureState.postureFlat,
                  ),
                ],
              ),
              child: Builder(
                builder: (ctx) {
                  rootCtx = ctx;
                  return const Scaffold(body: SizedBox.shrink());
                },
              ),
            ),
          ),
        );

        const strings = KiteonStrings(true);

        // 1. Usage Quick Sheet -> 2 provider cards side-by-side (same Y, distinct X)
        showUsageQuickSheet(context: rootCtx, controller: ctrl, strings: strings);
        await _pump(tester);
        expect(find.byKey(const Key('usage_providers_grid')), findsOneWidget);
        final r0 = tester.getRect(find.byKey(const Key('usage_provider_card_p_claude')));
        final r1 = tester.getRect(find.byKey(const Key('usage_provider_card_p_codex')));
        expect((r0.top - r1.top).abs(), lessThan(4.0));
        expect(r1.left, greaterThan(r0.right));
        Navigator.of(rootCtx).pop();
        await _pump(tester);

        // 2. Host Switcher Sheet -> 2 host cards side-by-side
        showHostSwitcherSheet(context: rootCtx, controller: ctrl, strings: strings);
        await _pump(tester);
        final h1 = tester.getRect(find.byKey(const Key('saved_host_tile_d_wide')));
        final h2 = tester.getRect(find.byKey(const Key('saved_host_tile_d_wide_2')));
        expect((h1.top - h2.top).abs(), lessThan(4.0));
        expect(h2.left, greaterThan(h1.right));
        Navigator.of(rootCtx).pop();
        await _pump(tester);

        // 3. Mode Picker Sheet -> 2-column mode choices
        showModePickerSheet(
          context: rootCtx,
          controller: ctrl,
          thread: ctrl.activeThread!,
          strings: strings,
        );
        await _pump(tester);
        final m1 = tester.getRect(find.byKey(const Key('mode_choice_code')));
        final m2 = tester.getRect(find.byKey(const Key('mode_choice_architect')));
        expect((m1.top - m2.top).abs(), lessThan(4.0));
        expect(m2.left, greaterThan(m1.right));
        Navigator.of(rootCtx).pop();
        await _pump(tester);

        // 4. Backend Capabilities Sheet -> renders cleanly with zero overflow at wide width
        showBackendCapabilitiesSheet(
          context: rootCtx,
          controller: ctrl,
          strings: strings,
        );
        await _pump(tester);
        expect(find.byKey(const Key('backend_capability_card')), findsOneWidget);
        Navigator.of(rootCtx).pop();
        await _pump(tester);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Batch 1 audit review regressions: unfold override survives unrelated prefs, 2.0x inline tabs zero overflow, Escape closes unfocused dropdown, route/lock clears exclusions',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        SystemGestureExclusionBridge.resetCacheForTest();
        final calls = <MethodCall>[];
        var shouldFailOnce = true;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          const MethodChannel('dev.kiteon/gesture_exclusion'),
          (call) async {
            calls.add(call);
            if (shouldFailOnce) {
              shouldFailOnce = false;
              throw PlatformException(code: 'TRANSIENT', message: 'retry');
            }
            return null;
          },
        );
        addTearDown(() {
          SystemGestureExclusionBridge.resetCacheForTest();
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(
            const MethodChannel('dev.kiteon/gesture_exclusion'),
            null,
          );
        });
        try {

        // Failed invoke does not poison cache; retry succeeds; setObscured clears & restores
        await SystemGestureExclusionBridge.sync(
          logicalSize: const Size(740, 780),
          devicePixelRatio: 2.0,
          leftEdge: true,
          rightEdge: false,
        );
        await SystemGestureExclusionBridge.sync(
          logicalSize: const Size(740, 780),
          devicePixelRatio: 2.0,
          leftEdge: true,
          rightEdge: false,
        );
        expect(calls.length, equals(2));
        await SystemGestureExclusionBridge.setObscured(true);
        expect((calls.last.arguments as Map)['rects'], isEmpty);
        await SystemGestureExclusionBridge.setObscured(false);
        expect((calls.last.arguments as Map)['rects'], isNotEmpty);

        // Unfold from active conversation -> unrelated pref mutation must NOT pop sidebar open
        final ctrl = await _bootWideController();
        final prefs = UiPrefsController(InMemoryBlobStore());
        addTearDown(() {
          ctrl.dispose();
          prefs.dispose();
        });
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await ctrl.selectThread('th_wide_1');
        await tester.pumpWidget(KiteonApp(controller: ctrl, uiPrefs: prefs));
        await _pump(tester);

        tester.view.physicalSize = const Size(600, 760);
        await _pump(tester);
        expect(find.byKey(const Key('toggle_pane_expanded_btn')), findsOneWidget);

        await prefs.setHomeGroupCollapsed('bucket_today', true);
        await prefs.setAutoDrainQueue(false);
        await _pump(tester);
        // Sidebar remains collapsed (unfold override preserved)
        expect(find.byKey(const Key('toggle_pane_expanded_btn')), findsOneWidget);
        expect(find.byKey(const Key('wide_sidebar_resize_divider')), findsNothing);

        // Open WorkspaceTabDropdown (which calls unfocus()), then press Escape -> closes!
        await tester.tap(find.byKey(const Key('workspace_tab_dropdown_trigger')));
        await _pump(tester);
        expect(find.byKey(const Key('workspace_tab_dropdown_panel')), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await _pump(tester);
        expect(find.byKey(const Key('workspace_tab_dropdown_panel')), findsNothing);

        // Pushing Settings route clears Android edge exclusions
        await tester.tap(find.byKey(const Key('settings_btn')));
        await _pump(tester);
        expect((calls.last.arguments as Map)['rects'], isEmpty);
        Navigator.of(tester.element(find.byKey(const Key('settings_theme_segment')))).pop();
        await _pump(tester);
        expect((calls.last.arguments as Map)['rects'], isNotEmpty);

        // 600dp @ 2.0x textScale inline WorkspaceInlineTabBar (sidebar collapsed -> 570dp >= 520dp)
        // renders with zero overflow or vertical clipping.
        await prefs.setDualPaneCollapsed(true);
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: Size(600, 760),
              textScaler: TextScaler.linear(2.0),
            ),
            child: KiteonApp(controller: ctrl, uiPrefs: prefs),
          ),
        );
        await _pump(tester);
        expect(find.byKey(const Key('workspace_inline_tab_bar')), findsOneWidget);
        expect(tester.takeException(), isNull);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets(
      'Cross-batch QA regressions: light-mode code-fade alpha blend, flush-right context counter, and 4-thread Demo Mode with Subagent & Plan',
      (tester) async {
        // 1. P0 #1: WideHorizontalScrollHint composites translucent c.surface onto c.card
        // so light-mode code-fade gradient never renders near-black (#0D0D0D).
        tester.view.physicalSize = const Size(760, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          MaterialApp(
            theme: KiteonTheme.light(),
            home: Builder(
              builder: (ctx) => Scaffold(
                body: WideHorizontalScrollHint(
                  fadeColor: ctx.colors.surface,
                  child: const SizedBox(width: 1400, height: 48, child: Text('wide code')),
                ),
              ),
            ),
          ),
        );
        await _pump(tester);
        final fadeBoxes = tester.widgetList<DecoratedBox>(find.byType(DecoratedBox));
        LinearGradient? fadeGrad;
        for (final box in fadeBoxes) {
          final dec = box.decoration;
          if (dec is BoxDecoration && dec.gradient is LinearGradient) {
            fadeGrad = dec.gradient! as LinearGradient;
            break;
          }
        }
        expect(fadeGrad, isNotNull);
        expect(fadeGrad!.colors.last.computeLuminance(), greaterThan(0.85));

        // 2. P1 #10 & P1 #14: Demo Mode seeds 4 threads (including Subagent + Plan on demo_thr_plan)
        // and wide UsageQuickSheet pins context usage counter flush-right near the card edge.
        final demoCtrl = SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
        addTearDown(demoCtrl.dispose);
        await demoCtrl.enterDemoMode();
        expect(demoCtrl.threads.length, greaterThanOrEqualTo(4));
        expect(demoCtrl.threads.any((t) => t.threadId == 'demo_thr_plan'), isTrue);

        await demoCtrl.selectThread('demo_thr_auth');
        await tester.pumpWidget(KiteonApp(controller: demoCtrl));
        await _pump(tester);

        await tester.tap(find.byKey(const Key('usage_quick_entry_btn')));
        await _pump(tester);
        final tokenFinder = find.textContaining('9.2k / 200k');
        expect(tokenFinder, findsOneWidget);
        final tokenRect = tester.getRect(tokenFinder);
        final sheetRect = tester.getRect(find.byKey(const Key('usage_quick_sheet')));
        // Counter must sit in the right quarter of the 704dp sheet (not floating at 50% center).
        expect(tokenRect.right, greaterThan(sheetRect.left + sheetRect.width * 0.72));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Foldable left sidebar touch expand/collapse regressions: steady conversation drag, short edge pull (no 18-42dp dead zone), short & diagonal sidebar left-swipe, divider snap, and vertical scroll guard',
      (tester) async {
        tester.view.physicalSize = const Size(760, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final ctrl = await _bootWideController();
        final prefs = UiPrefsController(
          InMemoryBlobStore(),
          initialDualPaneCollapsed: true,
        );
        addTearDown(() {
          ctrl.dispose();
          prefs.dispose();
        });
        await ctrl.selectThread('th_wide_1');

        await tester.pumpWidget(KiteonApp(controller: ctrl, uiPrefs: prefs));
        await _pump(tester);
        expect(find.byKey(const Key('toggle_pane_expanded_btn')), findsOneWidget);

        // 1. Short pull-right on collapsed handle (+26dp total, inside the old
        // 18-42dp tap-vs-drag dead zone) must reliably expand the sidebar.
        final handleCenter =
            tester.getCenter(find.byKey(const Key('toggle_pane_expanded_btn')));
        final shortPull = await tester.startGesture(handleCenter);
        await shortPull.moveBy(const Offset(13, 0));
        await tester.pump(const Duration(milliseconds: 40));
        await shortPull.moveBy(const Offset(13, 0));
        await tester.pump(const Duration(milliseconds: 120));
        await shortPull.up();
        await _pump(tester);
        expect(find.byKey(const Key('wide_sidebar_resize_divider')),
            findsOneWidget);

        // 2. Vertical scroll on sidebar must NOT accidentally collapse it.
        final sidebarCenter =
            tester.getCenter(find.byKey(const Key('wide_sidebar_swipe_region')));
        final vertScroll = await tester.startGesture(sidebarCenter);
        await vertScroll.moveBy(const Offset(-10, -100));
        await tester.pump(const Duration(milliseconds: 80));
        await vertScroll.up();
        await _pump(tester);
        expect(find.byKey(const Key('wide_sidebar_resize_divider')),
            findsOneWidget);

        // 3. Moderate steady left-swipe (-62dp total, paused before lift-off so
        // velocity ~ 0) on expanded sidebar must collapse cleanly (no 18-82dp dead zone).
        final slowLeft = await tester.startGesture(sidebarCenter);
        await slowLeft.moveBy(const Offset(-31, 0));
        await tester.pump(const Duration(milliseconds: 80));
        await slowLeft.moveBy(const Offset(-31, 0));
        await tester.pump(const Duration(milliseconds: 140));
        await slowLeft.up();
        await _pump(tester);
        expect(find.byKey(const Key('toggle_pane_expanded_btn')), findsOneWidget);

        // 4. Steady rightward drag (+84dp total, paused before lift-off so
        // velocity ~ 0) on conversation body must expand collapsed sidebar.
        final convCenter = tester
            .getCenter(find.byKey(const Key('wide_conversation_swipe_region')));
        final steadyRight = await tester.startGesture(convCenter);
        await steadyRight.moveBy(const Offset(42, 0));
        await tester.pump(const Duration(milliseconds: 80));
        await steadyRight.moveBy(const Offset(42, 0));
        await tester.pump(const Duration(milliseconds: 140));
        await steadyRight.up();
        await _pump(tester);
        expect(find.byKey(const Key('wide_sidebar_resize_divider')),
            findsOneWidget);

        // 5. Natural slightly diagonal left thumb-arc swipe (vertical slop hit
        // first by dy=+22 then predominantly horizontal dx=-86, dy=+28) over the
        // sidebar ListView must still collapse the sidebar instead of stalling.
        final diagLeft = await tester.startGesture(sidebarCenter);
        await diagLeft.moveBy(const Offset(-12, 22));
        await tester.pump(const Duration(milliseconds: 30));
        await diagLeft.moveBy(const Offset(-74, 6));
        await tester.pump(const Duration(milliseconds: 120));
        await diagLeft.up();
        await _pump(tester);
        expect(find.byKey(const Key('toggle_pane_expanded_btn')), findsOneWidget);

        // 6. Expand again, then drag divider left past snap-collapse threshold
        // (~170dp, paused before lift) must snap-collapse cleanly.
        await tester.tap(find.byKey(const Key('toggle_pane_expanded_btn')));
        await _pump(tester);
        expect(find.byKey(const Key('wide_sidebar_resize_divider')),
            findsOneWidget);
        final divCenter = tester
            .getCenter(find.byKey(const Key('wide_sidebar_resize_divider')));
        final targetDragDx = (170.0 - divCenter.dx).clamp(-220.0, -80.0);
        final divLeft = await tester.startGesture(divCenter);
        await divLeft.moveBy(Offset(targetDragDx * 0.5, 0));
        await tester.pump(const Duration(milliseconds: 60));
        await divLeft.moveBy(Offset(targetDragDx * 0.5, 0));
        await tester.pump(const Duration(milliseconds: 140));
        await divLeft.up();
        await _pump(tester);
        expect(find.byKey(const Key('toggle_pane_expanded_btn')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
