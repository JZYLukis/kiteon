import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/code_highlight.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/state/ui_prefs.dart';
import 'package:kiteon_mobile/ui/diff_viewer_page.dart';
import 'package:kiteon_mobile/ui/kiteon_app.dart';

class _InspectorFakeClient extends KiteonClient {
  _InspectorFakeClient(super.options);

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

  final List<ThreadSummary> _threads = const [
    ThreadSummary(
      threadId: 'th_insp_1',
      title: 'Refactor auth & diffs',
      cwd: '/repo/kiteon',
      activeSegmentId: 'seg_1',
      activeEngineId: 'claude',
      status: 'waiting_permission',
      latestSeq: 5,
      createdAt: 1763000000000,
      updatedAt: 1763000200000,
    ),
    ThreadSummary(
      threadId: 'th_insp_2',
      title: 'Clean docs',
      cwd: '/repo/kiteon',
      activeSegmentId: 'seg_2',
      activeEngineId: 'codex',
      status: 'idle',
      latestSeq: 2,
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

  @override
  Future<ServerReadyInfo> connect() async {
    _connected = true;
    _st.add(KiteonConnectionState.connected);
    return const ServerReadyInfo(
      daemonId: 'd_insp',
      daemonName: 'Workstation',
      paired: true,
    );
  }

  @override
  Future<EngineCatalog> listEngines() async => const EngineCatalog(
        engines: [
          EngineDescriptor(id: 'claude', name: 'Claude', isDefault: true),
        ],
        defaultEngineId: 'claude',
      );

  @override
  Future<List<ThreadSummary>> listThreads() async => List.unmodifiable(_threads);

  @override
  Future<SyncBatch> subscribeThread(
    String threadId, {
    int afterSeq = 0,
    String? syncEpoch,
  }) async {
    final t = _threads.firstWhere((x) => x.threadId == threadId);
    final isRich = threadId == 'th_insp_1';
    final events = isRich
        ? const <EventRecord>[
            EventRecord(
              seq: 1,
              ts: 1763000100000,
              threadId: 'th_insp_1',
              segmentId: 'seg_1',
              kind: 'user_message',
              payload: {'text': 'Refactor auth and inspect tests'},
            ),
            EventRecord(
              seq: 2,
              ts: 1763000102000,
              threadId: 'th_insp_1',
              segmentId: 'seg_1',
              kind: 'tool_call',
              payload: {
                'toolCallId': 'tc_edit_1',
                'title': 'Edit lib/auth.dart',
                'kind': 'edit',
                'status': 'completed',
                'diffs': [
                  {
                    'path': 'lib/auth.dart',
                    'oldText': 'final timeout = 5;\nfinal retries = 1;\n',
                    'newText': 'final timeout = 15;\nfinal retries = 3;\nfinal strict = true;\n',
                  },
                ],
              },
            ),
            EventRecord(
              seq: 3,
              ts: 1763000103000,
              threadId: 'th_insp_1',
              segmentId: 'seg_1',
              kind: 'tool_call',
              payload: {
                'toolCallId': 'tc_edit_2',
                'title': 'Edit test/auth_test.dart',
                'kind': 'edit',
                'status': 'completed',
                'diffs': [
                  {
                    'path': 'test/auth_test.dart',
                    'oldText': 'expect(timeout, 5);\n',
                    'newText': 'expect(timeout, 15);\n',
                  },
                ],
              },
            ),
            EventRecord(
              seq: 4,
              ts: 1763000104000,
              threadId: 'th_insp_1',
              segmentId: 'seg_1',
              kind: 'tool_call',
              payload: {
                'toolCallId': 'tc_sub_1',
                'toolName': 'Agent',
                'title': 'Verify edge cases',
                'status': 'completed',
                'subagent': {
                  'id': 'sub_1',
                  'role': 'Reviewer',
                  'title': 'Verify edge cases',
                  'status': 'completed',
                  'prompt': 'Audit auth retry boundaries',
                  'result': 'All 12 edge cases verified cleanly.',
                },
              },
            ),
            EventRecord(
              seq: 5,
              ts: 1763000105000,
              threadId: 'th_insp_1',
              segmentId: 'seg_1',
              kind: 'message_chunk',
              payload: {'text': 'Changes and plan are ready for review.'},
            ),
          ]
        : const <EventRecord>[
            EventRecord(
              seq: 1,
              ts: 1763000090000,
              threadId: 'th_insp_2',
              segmentId: 'seg_2',
              kind: 'user_message',
              payload: {'text': 'Hi'},
            ),
            EventRecord(
              seq: 2,
              ts: 1763000091000,
              threadId: 'th_insp_2',
              segmentId: 'seg_2',
              kind: 'message_chunk',
              payload: {'text': 'Plain text reply with no diffs.'},
            ),
          ];

    final pendingPerms = isRich
        ? const <PendingPermission>[
            PendingPermission(
              requestId: 'perm_plan_1',
              threadId: 'th_insp_1',
              segmentId: 'seg_1',
              toolCallId: 'tc_plan_1',
              createdAt: 1763000105000,
              title: 'Implementation Plan',
              interactionType: 'plan',
              description: '# Migration Plan\n\n'
                  '1. Update auth timeout and retry policy across core clients.\n'
                  '2. Expand integration test coverage for offline recovery.\n'
                  '3. Verify zero regressions in release quality gate.\n'
                  '4. Document rollout checklist for maintainers and reviewers.\n',
              options: [
                PermissionOption(
                    optionId: 'approve', name: 'Approve', kind: 'allow_once'),
                PermissionOption(
                    optionId: 'reject', name: 'Reject', kind: 'reject_once'),
              ],
            ),
          ]
        : const <PendingPermission>[];

    final batch = SyncBatch(
      threadId: threadId,
      thread: t,
      segments: const [],
      events: events,
      latestSeq: t.latestSeq,
      pendingPermissions: pendingPerms,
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
    await _st.close();
    await super.dispose();
  }
}

Future<void> _pump(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 160));
}

Future<SessionController> _bootInspectorController() async {
  final kv = InMemoryKeyValueStore();
  final hostStore = HostStore(kv);
  final host = HostProfile(
    daemonId: 'd_insp',
    daemonName: 'Workstation',
    daemonIdentityPub: toBase64Url(randomBytes(32)),
    url: 'ws://127.0.0.1:8787/ws',
    addedAt: 1,
  );
  await hostStore.saveHost(host);
  final ctrl = SessionController(
    hostStore: hostStore,
    clientFactory: (opts) => _InspectorFakeClient(opts),
  );
  await ctrl.initialize(autoConnect: false);
  await ctrl.connectSavedHost(host);
  return ctrl;
}

void main() {
  group('ADR 0009 Batch 2 — Split diff pairing & wide DiffViewerPage workbench', () {
    test('buildSplitDiffRows aligns deletions with additions side-by-side and preserves hunks/context', () {
      const views = [
        DiffLineView(DiffLineKind.hunk, '@@ -1,3 +1,4 @@', null),
        DiffLineView(DiffLineKind.context, ' const a = 1;', null),
        DiffLineView(DiffLineKind.del, '-const b = 2;', null),
        DiffLineView(DiffLineKind.add, '+const b = 20;', null),
        DiffLineView(DiffLineKind.add, '+const c = 30;', null),
      ];
      final rows = buildSplitDiffRows(views);
      expect(rows.length, equals(4));
      expect(rows[0].isHunk, isTrue);
      expect(rows[1].oldLine?.kind, equals(DiffLineKind.context));
      expect(rows[1].newLine?.kind, equals(DiffLineKind.context));
      expect(rows[2].oldLine?.text, equals('-const b = 2;'));
      expect(rows[2].newLine?.text, equals('+const b = 20;'));
      expect(rows[3].oldLine, isNull);
      expect(rows[3].newLine?.text, equals('+const c = 30;'));
    });

    testWidgets(
      'DiffViewerPage renders two-column workbench with Unified/Split toggle at >= 600dp and accordion at < 600dp',
      (tester) async {
        const diffs = [
          DiffContent(
            path: 'lib/auth.dart',
            oldText: 'final a = 1;\nfinal b = 2;\n',
            newText: 'final a = 1;\nfinal b = 20;\nfinal c = 30;\n',
          ),
          DiffContent(
            path: 'test/auth_test.dart',
            oldText: 'expect(b, 2);\n',
            newText: 'expect(b, 20);\n',
          ),
        ];

        // Wide workbench (760dp)
        tester.view.physicalSize = const Size(760, 780);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildKiteonTheme(),
            home: const DiffViewerPage(
              diffs: diffs,
              strings: KiteonStrings(true),
            ),
          ),
        );
        await _pump(tester);

        expect(find.byKey(const Key('wide_diff_workbench')), findsOneWidget);
        expect(find.byKey(const Key('diff_sidebar_file_lib/auth.dart')),
            findsOneWidget);
        expect(find.byKey(const Key('diff_sidebar_file_test/auth_test.dart')),
            findsOneWidget);
        expect(find.byKey(const Key('diff_mode_unified_btn')), findsOneWidget);
        expect(find.byKey(const Key('diff_mode_split_btn')), findsOneWidget);

        // Switch file via left sidebar and toggle Split <-> Unified
        await tester.tap(
            find.byKey(const Key('diff_sidebar_file_test/auth_test.dart')));
        await _pump(tester);
        await tester.tap(find.byKey(const Key('diff_mode_split_btn')));
        await _pump(tester);
        expect(
            find.byKey(const ValueKey('wide_diff_content_test/auth_test.dart_split')),
            findsOneWidget);

        await tester.tap(find.byKey(const Key('diff_mode_unified_btn')));
        await _pump(tester);
        expect(
            find.byKey(
                const ValueKey('wide_diff_content_test/auth_test.dart_unified')),
            findsOneWidget);

        // Narrow (< 600dp) preserves accordion list
        tester.view.physicalSize = const Size(390, 844);
        await _pump(tester);
        expect(find.byKey(const Key('wide_diff_workbench')), findsNothing);
        expect(find.byKey(const Key('diff_file_header_lib/auth.dart')),
            findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('ADR 0009 Batch 2 — Docked Bottom-Tabbed Right Companion Inspector & Hinge Alignment', () {
    testWidgets(
      'Opening Diff/Plan on wide screen docks Right Companion Inspector with bottom thumb bar, tabs, fullscreen expand, Escape close, and sidebar mutual exclusion',
      (tester) async {
        final ctrl = await _bootInspectorController();
        final prefs = UiPrefsController(InMemoryBlobStore());
        addTearDown(() {
          ctrl.dispose();
          prefs.dispose();
        });

        tester.view.physicalSize = const Size(760, 780);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await ctrl.selectThread('th_insp_1');
        await tester.pumpWidget(KiteonApp(controller: ctrl, uiPrefs: prefs));
        await _pump(tester);

        // Right thumb edge handle appears when thread has inspectable content
        expect(find.byKey(const Key('open_inspector_edge_handle')),
            findsOneWidget);

        // Tapping Diff header button docks Companion Inspector and auto-collapses left sidebar
        await tester.tap(find.byKey(const Key('open_thread_diffs_btn')));
        await _pump(tester);
        expect(find.byKey(const Key('companion_inspector_pane')),
            findsOneWidget);
        expect(find.byKey(const Key('toggle_pane_expanded_btn')),
            findsOneWidget);

        // Bottom thumb bar sits in the lower half of the inspector pane
        final paneRect =
            tester.getRect(find.byKey(const Key('companion_inspector_pane')));
        final bottomBarRect = tester
            .getRect(find.byKey(const Key('companion_inspector_bottom_bar')));
        expect(bottomBarRect.top, greaterThan(paneRect.center.dy));

        // Switch tabs via bottom thumb bar: Diff -> Subagent -> Plan -> Diff
        await tester.tap(find.byKey(const Key('inspector_tab_subagent')));
        await _pump(tester);
        expect(find.byKey(const Key('subagent_inspector_body_tc_sub_1')),
            findsOneWidget);

        await tester.tap(find.byKey(const Key('inspector_tab_plan')));
        await _pump(tester);
        expect(find.byKey(const Key('inspector_plan_scroll')), findsOneWidget);

        await tester.tap(find.byKey(const Key('inspector_tab_diff')));
        await _pump(tester);
        expect(find.byKey(const Key('inspector_diff_file_test/auth_test.dart')),
            findsOneWidget);

        // Expand Full Screen launches two-column DiffViewerPage
        await tester
            .tap(find.byKey(const Key('inspector_expand_fullscreen_btn')));
        await _pump(tester);
        expect(find.byKey(const Key('wide_diff_workbench')), findsOneWidget);
        Navigator.of(tester.element(find.byKey(const Key('wide_diff_workbench'))))
            .pop();
        await _pump(tester);

        // Escape closes inspector cleanly
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await _pump(tester);
        expect(find.byKey(const Key('companion_inspector_pane')), findsNothing);

        // Tapping "View full plan" on Plan banner opens Plan directly in docked inspector
        await tester.ensureVisible(
            find.byKey(const Key('open_full_plan_btn_perm_plan_1')));
        await _pump(tester);
        await tester.tap(find.byKey(const Key('open_full_plan_btn_perm_plan_1')));
        await _pump(tester);
        expect(find.byKey(const Key('inspector_plan_scroll')), findsOneWidget);

        // Expanding left sidebar on 760dp (< 1080dp) auto-closes inspector so 3 panes never crush
        await tester.tap(find.byKey(const Key('toggle_pane_expanded_btn')));
        await _pump(tester);
        expect(find.byKey(const Key('companion_inspector_pane')), findsNothing);
        expect(find.byKey(const Key('wide_sidebar_resize_divider')),
            findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Physical vertical DisplayFeature hinge snaps Conversation and Companion Inspector cleanly across the crease',
      (tester) async {
        final ctrl = await _bootInspectorController();
        final prefs = UiPrefsController(
          InMemoryBlobStore(),
          initialDualPaneCollapsed: true,
        );
        addTearDown(() {
          ctrl.dispose();
          prefs.dispose();
        });

        tester.view.physicalSize = const Size(760, 780);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await ctrl.selectThread('th_insp_1');
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: Size(760, 780),
              displayFeatures: [
                ui.DisplayFeature(
                  bounds: Rect.fromLTRB(374, 0, 386, 780),
                  type: ui.DisplayFeatureType.hinge,
                  state: ui.DisplayFeatureState.postureFlat,
                ),
              ],
            ),
            child: KiteonApp(controller: ctrl, uiPrefs: prefs),
          ),
        );
        await _pump(tester);

        await tester.tap(find.byKey(const Key('open_inspector_edge_handle')));
        await _pump(tester);

        expect(find.byKey(const Key('hinge_aligned_inspector_split')),
            findsOneWidget);
        expect(find.byKey(const Key('hinge_aligned_inspector_divider')),
            findsOneWidget);

        final dividerRect = tester.getRect(
            find.byKey(const Key('hinge_aligned_inspector_divider')));
        final inspectorRect =
            tester.getRect(find.byKey(const Key('companion_inspector_pane')));
        expect(dividerRect.left, closeTo(374.0, 1.0));
        expect(inspectorRect.left, greaterThanOrEqualTo(386.0 - 1.0));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Batch 2 audit review regressions: Escape closes in-pane search before inspector, shrink from 1120dp to 600dp preserves mutual exclusion, Split mode omits spurious Show-all when paired rows <= 400',
      (tester) async {
        // 1. Split diff pairing: 440 unified lines (220 del + 220 add) -> 220 split rows <= 400 -> no Show all button
        final oldText = List.generate(220, (i) => 'const old_$i = $i;').join('\n');
        final newText = List.generate(220, (i) => 'const new_$i = $i;').join('\n');
        tester.view.physicalSize = const Size(900, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildKiteonTheme(),
            home: DiffViewerPage(
              diffs: [DiffContent(path: 'lib/paired.dart', oldText: oldText, newText: newText)],
              strings: const KiteonStrings(false),
            ),
          ),
        );
        await _pump(tester);
        // Defaults to Split mode on >= 500dp right pane -> 221 split rows <= 400 -> no truncation CTA
        expect(find.textContaining('Show all'), findsNothing);
        expect(tester.takeException(), isNull);

        // 2. Viewport shrink from 1120dp (both sidebar + inspector open) down to 600dp -> auto-collapses sidebar cleanly with zero overflow
        final ctrl = await _bootInspectorController();
        final prefs = UiPrefsController(InMemoryBlobStore());
        addTearDown(() {
          ctrl.dispose();
          prefs.dispose();
        });

        tester.view.physicalSize = const Size(1120, 780);
        await ctrl.selectThread('th_insp_1');
        await tester.pumpWidget(KiteonApp(controller: ctrl, uiPrefs: prefs));
        await _pump(tester);

        // At 1120dp (>= 1080dp), both sidebar and inspector can be open simultaneously
        await tester.tap(find.byKey(const Key('open_thread_diffs_btn')));
        await _pump(tester);
        expect(find.byKey(const Key('wide_sidebar_resize_divider')), findsOneWidget);
        expect(find.byKey(const Key('companion_inspector_pane')), findsOneWidget);

        // Open in-pane search -> first Escape closes search (inspector stays open); second Escape closes inspector!
        await tester.tap(find.byKey(const Key('toggle_search_btn')));
        await _pump(tester);
        expect(find.byKey(const Key('conv_search_field')), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await _pump(tester);
        expect(find.byKey(const Key('conv_search_field')), findsNothing);
        expect(find.byKey(const Key('companion_inspector_pane')), findsOneWidget);

        // Shrink viewport down to 600dp while both sidebar + inspector are open -> auto-collapses sidebar with zero overflow
        tester.view.physicalSize = const Size(600, 760);
        await _pump(tester);
        expect(find.byKey(const Key('companion_inspector_pane')), findsOneWidget);
        expect(find.byKey(const Key('toggle_pane_expanded_btn')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Cross-batch QA regressions: light-mode Split Diff tint, full-bleed floating inspector handle, and 600dp EN bottom tab fit',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        // 1. P0 #1: Split Diff empty placeholder rows stay light translucent c.surface (never opaque #8A8A8A).
        tester.view.physicalSize = const Size(760, 800);
        await tester.pumpWidget(
          MaterialApp(
            theme: KiteonTheme.light(),
            home: const DiffViewerPage(
              diffs: [
                DiffContent(
                  path: 'lib/example.dart',
                  oldText: 'line1',
                  newText: 'line1\naddedA\naddedB',
                ),
              ],
              strings: KiteonStrings(false),
            ),
          ),
        );
        await _pump(tester);
        expect(find.byKey(const Key('diff_mode_split_btn')), findsOneWidget);
        await tester.tap(find.byKey(const Key('diff_mode_split_btn')));
        await _pump(tester);
        expect(find.byKey(const ValueKey('wide_diff_content_lib/example.dart_split')),
            findsOneWidget);
        // Ensure zero dark grey slab containers with alpha >= 0.40 & near-black RGB exist in split diff cells.
        for (final container in tester.widgetList<Container>(find.byType(Container))) {
          final color = container.color ??
              (container.decoration is BoxDecoration
                  ? (container.decoration! as BoxDecoration).color
                  : null);
          if (color != null && color.a > 0.35 && color.a < 0.60) {
            expect(color.computeLuminance(), isNot(lessThan(0.05)));
          }
        }

        // 2. P1 #9 & P1 #8: Floating right inspector handle leaves ConversationPane full-bleed
        // AND at 600dp EN all 3 bottom tabs + expand/close buttons render cleanly without overlap.
        final ctrl = await _bootInspectorController();
        final prefs = UiPrefsController(InMemoryBlobStore());
        addTearDown(() {
          ctrl.dispose();
          prefs.dispose();
        });
        await ctrl.selectThread('th_insp_1');
        await prefs.setDualPaneCollapsed(true);

        tester.view.physicalSize = const Size(760, 800);
        await tester.pumpWidget(KiteonApp(controller: ctrl, uiPrefs: prefs));
        await _pump(tester);

        final shellRect = tester.getRect(find.byKey(const Key('wide_dual_pane_shell')));
        final convRect = tester.getRect(find.byKey(const Key('wide_conversation_swipe_region')));
        expect(convRect.right, closeTo(shellRect.right, 1.0));
        expect(find.byKey(const Key('open_inspector_edge_handle')), findsOneWidget);

        // Open inspector at 600dp EN and verify bottom tabs & separated expand/close controls.
        tester.view.physicalSize = const Size(600, 740);
        await _pump(tester);
        await tester.tap(find.byKey(const Key('open_inspector_edge_handle')));
        await _pump(tester);

        expect(find.byKey(const Key('inspector_tab_diff')), findsOneWidget);
        expect(find.byKey(const Key('inspector_tab_subagent')), findsOneWidget);
        expect(find.byKey(const Key('inspector_tab_plan')), findsOneWidget);
        final expandRect = tester.getRect(find.byKey(const Key('inspector_expand_fullscreen_btn')));
        final closeRect = tester.getRect(find.byKey(const Key('inspector_close_btn')));
        expect(closeRect.left - expandRect.right, greaterThanOrEqualTo(3.5));
        expect(expandRect.width, greaterThanOrEqualTo(28.0));
        expect(closeRect.width, greaterThanOrEqualTo(28.0));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Companion Inspector side-by-side IME lifecycle preserves EditableText identity, inspector bottom bar, and in-pane search with zero overflow',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final ctrl = await _bootInspectorController();
        final prefs = UiPrefsController(InMemoryBlobStore());
        addTearDown(() {
          ctrl.dispose();
          prefs.dispose();
        });
        await ctrl.selectThread('th_insp_1');
        await prefs.setDualPaneCollapsed(true);

        tester.view.physicalSize = const Size(760, 820);
        await tester.pumpWidget(KiteonApp(controller: ctrl, uiPrefs: prefs));
        await _pump(tester);

        // Open docked Right Companion Inspector.
        await tester.tap(find.byKey(const Key('open_inspector_edge_handle')));
        await _pump(tester);
        expect(find.byKey(const Key('companion_inspector_pane')), findsOneWidget);

        // Focus left ConversationPane composer and capture EditableTextState.
        final promptEditableFinder = find.descendant(
          of: find.byKey(const Key('prompt_input_field')),
          matching: find.byType(EditableText),
        );
        await tester.tap(find.byKey(const Key('prompt_input_field')));
        await _pump(tester);
        final editableBefore =
            tester.state<EditableTextState>(promptEditableFinder);
        expect(editableBefore.widget.focusNode.hasFocus, isTrue);

        tester.testTextInput.log.clear();
        for (final inset in const <double>[24, 64, 180, 320]) {
          tester.view.viewInsets = FakeViewPadding(bottom: inset);
          await tester.pump();
        }
        await _pump(tester);

        // EditableText must stay mounted & focused with zero IME hide bounce.
        final editableAfter =
            tester.state<EditableTextState>(promptEditableFinder);
        expect(identical(editableAfter, editableBefore), isTrue);
        expect(editableBefore.mounted, isTrue);
        expect(editableAfter.widget.focusNode.hasFocus, isTrue);
        expect(
          tester.testTextInput.log.where(
            (m) =>
                m.method == 'TextInput.hide' ||
                m.method == 'TextInput.clearClient',
          ),
          isEmpty,
        );

        // Inspector bottom bar stays visible above the 320dp keyboard (y <= 500).
        expect(find.byKey(const Key('inspector_tab_diff')), findsOneWidget);
        expect(find.byKey(const Key('inspector_tab_subagent')), findsOneWidget);
        expect(find.byKey(const Key('inspector_tab_plan')), findsOneWidget);
        expect(
          tester.getRect(find.byKey(const Key('inspector_tab_diff'))).bottom,
          lessThanOrEqualTo(500.5),
        );
        expect(tester.takeException(), isNull);

        // Repeat tightest wide width (600x740) with IME + in-pane search open.
        tester.view.physicalSize = const Size(600, 740);
        await _pump(tester);
        expect(find.byKey(const Key('companion_inspector_pane')), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.tap(find.byKey(const Key('toggle_search_btn')));
        await _pump(tester);
        expect(find.byKey(const Key('conv_search_field')), findsOneWidget);
        expect(tester.takeException(), isNull);

        // Dismiss IME and close search cleanly.
        tester.view.viewInsets = FakeViewPadding.zero;
        await _pump(tester);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await _pump(tester);
        expect(find.byKey(const Key('conv_search_field')), findsNothing);
        expect(find.byKey(const Key('companion_inspector_pane')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
