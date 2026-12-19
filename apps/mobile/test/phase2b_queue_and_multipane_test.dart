import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/demo/demo_client.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/server_queue_controller.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/ui/async_question_card.dart';
import 'package:kiteon_mobile/ui/multi_pane_cockpit.dart';
import 'package:kiteon_mobile/ui/server_queue_section.dart';

Widget _wrap(Widget child, {double width = 420, double height = 700}) {
  return MaterialApp(
    theme: buildKiteonTheme(Brightness.light),
    home: Scaffold(
      body: SizedBox(width: width, height: height, child: child),
    ),
  );
}

class _Phase2BFakeClient extends DemoKiteonClient {
  _Phase2BFakeClient(super.options, {required this.caps, required this.waitingThreadIndex});

  final BackendCapabilitiesSnapshot caps;
  final int waitingThreadIndex;

  @override
  Future<BackendCapabilitiesSnapshot> getCapabilities() async => caps;

  @override
  Future<List<ThreadSummary>> listThreads() async {
    final base = await super.listThreads();
    return [
      for (var i = 0; i < base.length; i++)
        ThreadSummary(
          threadId: base[i].threadId,
          title: base[i].title,
          cwd: base[i].cwd,
          activeSegmentId: base[i].activeSegmentId,
          activeEngineId: base[i].activeEngineId,
          status: i == waitingThreadIndex ? 'waiting_permission' : 'idle',
          latestSeq: base[i].latestSeq,
          createdAt: base[i].createdAt,
          updatedAt: 10000 - i,
        ),
    ];
  }
}

const _allNative = BackendCapabilitiesMap(
  compliantAccess: CapabilityItemStatus(level: CapabilitySupportLevel.native),
  sessionCrud: CapabilityItemStatus(level: CapabilitySupportLevel.native),
  turnStreaming: CapabilityItemStatus(level: CapabilitySupportLevel.native),
  losslessSync: CapabilityItemStatus(level: CapabilitySupportLevel.native),
  liveDesktopContinuity: CapabilityItemStatus(level: CapabilitySupportLevel.native),
  processTransparency: CapabilityItemStatus(level: CapabilitySupportLevel.native),
  structuredDiff: CapabilityItemStatus(level: CapabilitySupportLevel.native),
  permissionApproval: CapabilityItemStatus(level: CapabilitySupportLevel.native),
  runtimeControls: CapabilityItemStatus(level: CapabilitySupportLevel.native),
  imageAttachments: CapabilityItemStatus(level: CapabilitySupportLevel.native),
  historyPagination: CapabilityItemStatus(level: CapabilitySupportLevel.native),
  commandsAndContext: CapabilityItemStatus(level: CapabilitySupportLevel.native),
  workspaceHierarchy: CapabilityItemStatus(level: CapabilitySupportLevel.native),
  crossEngineHandoff: CapabilityItemStatus(level: CapabilitySupportLevel.native),
  providerUsage: CapabilityItemStatus(level: CapabilitySupportLevel.native),
);

void main() {
  const sEn = KiteonStrings(false);

  group('Phase 2B ServerQueueSection & AsyncQuestionCard', () {
    testWidgets('triggers steer, move, edit, delete, resume and clears on disconnect', (tester) async {
      final calls = <String>[];
      final completer = Completer<ServerQueueSnapshot?>();
      final ctrl = ServerQueueController(
        performQueueAction: ({
          required threadId,
          required action,
          messageId,
          text,
          includeBeforeMessageId = false,
          beforeMessageId,
          afterMessageId,
        }) async {
          calls.add('$action:${messageId ?? ''}:${text ?? ''}:${beforeMessageId ?? ''}:${afterMessageId ?? ''}');
          if (action == 'resume') return completer.future;
          return null;
        },
        skipAsyncQuestionAction: ({required threadId, required itemId}) async {
          calls.add('skip:$itemId');
        },
      );
      addTearDown(ctrl.dispose);

      const snap = ServerQueueSnapshot(
        items: [
          ServerQueuedMessageItem(
            messageId: 'm1',
            position: 0,
            text: 'First queued',
            state: 'waiting',
            sendActionHint: 'steer',
            editable: true,
          ),
          ServerQueuedMessageItem(
            messageId: 'm2',
            position: 1,
            text: 'Second queued',
            state: 'returned',
            returnedReason: 'Rate limited',
            sendActionHint: 'interrupt',
            editable: true,
          ),
        ],
        pausedReason: 'stopped',
        nextMessageId: 'm1',
        steeringMode: 'inject',
      );

      await tester.pumpWidget(_wrap(ServerQueueSection(
        threadId: 't1',
        snapshot: snap,
        controller: ctrl,
        strings: sEn,
      )));
      await tester.pumpAndSettle();

      expect(find.text('Steer ↳'), findsOneWidget);
      expect(find.text('Interrupt & send'), findsOneWidget);
      expect(find.text('Queue paused (stopped)'), findsOneWidget);

      await tester.tap(find.byKey(const Key('server_queue_send_m1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('server_queue_down_m1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('server_queue_up_m2')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('server_queue_delete_m2')));
      await tester.pumpAndSettle();

      // Edit flow preserves exact text
      await tester.tap(find.byKey(const Key('server_queue_edit_m1')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('server_queue_edit_field_m1')),
        '  Updated draft  ',
      );
      await tester.tap(find.byKey(const Key('server_queue_edit_save_m1')));
      await tester.pumpAndSettle();

      // Resume + clear invalidates stale completion
      await tester.tap(find.byKey(const Key('server_queue_resume_btn')));
      await tester.pump();
      ctrl.clear();
      completer.completeError(Exception('stale error'));
      await tester.pumpAndSettle();
      expect(ctrl.errorFor('t1'), isNull);

      expect(calls, contains('send_now:m1:::'));
      expect(calls, contains('move:m1:::m2'));
      expect(calls, contains('move:m2::m1:'));
      expect(calls, contains('delete:m2:::'));
      expect(calls, contains('edit:m1:  Updated draft  ::'));
      expect(calls, contains('resume::::'));
    });

    testWidgets('AsyncQuestionCard stays non-blocking alongside editable composer and triggers reply/skip',
        (tester) async {
      var replied = false;
      var skipped = false;
      final textCtrl = TextEditingController();
      addTearDown(textCtrl.dispose);

      await tester.pumpWidget(_wrap(Column(
        children: [
          AsyncQuestionCard(
            question: const AsyncQuestionNotice(
              itemId: 'aq_1',
              text: 'Should I run integration tests?',
            ),
            strings: sEn,
            onReply: () => replied = true,
            onSkip: () => skipped = true,
          ),
          TextField(key: const Key('mock_composer'), controller: textCtrl),
        ],
      )));

      // Composer remains immediately editable
      await tester.enterText(find.byKey(const Key('mock_composer')), 'Yes please');
      expect(textCtrl.text, 'Yes please');

      await tester.tap(find.byKey(const Key('async_question_reply_btn')));
      await tester.tap(find.byKey(const Key('async_question_skip_btn')));
      expect(replied, isTrue);
      expect(skipped, isTrue);
    });
  });

  group('Phase 2B multi-connector fail-closed & MultiPaneCockpit waiting border', () {
    test('supportsServerQueueFor and supportsAsyncQuestionsFor fail closed across multi-connector hosts', () async {
      final hostStore = HostStore(InMemoryKeyValueStore());
      const host = HostProfile(
        daemonId: 'd_fc',
        daemonName: 'FC Host',
        url: 'ws://127.0.0.1:8765/ws',
        daemonIdentityPub: 'pub_fc',
        addedAt: 1000,
      );
      await hostStore.saveHost(host);

      const allNative = _allNative;
      final multiCaps = BackendCapabilitiesSnapshot(
        schemaVersion: 1,
        backendId: 'aggregate',
        displayName: 'Hub',
        continuityMode: BackendContinuityMode.liveDesktop,
        protocolSummary: 'Hub',
        deleteSemantics: ThreadDeleteSemantics.archive,
        capabilities: allNative,
        extensions: const BackendCapabilityExtensions(
          serverQueue: true,
          asyncQuestions: true,
        ),
        connectors: [
          ConnectorCapabilitySummary(
            connectorId: 'orca',
            displayName: 'Orca',
            status: ConnectorHealthStatus.online,
            continuityMode: BackendContinuityMode.liveDesktop,
            protocolSummary: 'E2EE v2',
            deleteSemantics: ThreadDeleteSemantics.archive,
            capabilities: allNative,
            extensions: const BackendCapabilityExtensions(
              serverQueue: true,
              asyncQuestions: true,
            ),
          ),
          ConnectorCapabilitySummary(
            connectorId: 'acp',
            displayName: 'ACP',
            status: ConnectorHealthStatus.online,
            continuityMode: BackendContinuityMode.headlessLocal,
            protocolSummary: 'stdio',
            deleteSemantics: ThreadDeleteSemantics.delete,
            capabilities: allNative,
          ),
        ],
      );

      final ctrl = SessionController(
        hostStore: hostStore,
        clientFactory: (opts) => _Phase2BFakeClient(opts, caps: multiCaps, waitingThreadIndex: -1),
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize(autoConnect: false);
      await ctrl.connectSavedHost(host);

      const orcaThread = ThreadSummary(
        threadId: 'kconn::orca::s1',
        title: 'Orca',
        cwd: '/repo',
        activeSegmentId: 'seg_1',
        activeEngineId: 'codex',
        status: 'running',
        latestSeq: 1,
        createdAt: 1,
        updatedAt: 2,
        connectorId: 'orca',
      );
      const acpThread = ThreadSummary(
        threadId: 'kconn::acp::a1',
        title: 'ACP',
        cwd: '/repo',
        activeSegmentId: 'seg_1',
        activeEngineId: 'agy',
        status: 'running',
        latestSeq: 1,
        createdAt: 1,
        updatedAt: 2,
        connectorId: 'acp',
      );
      const unknownThread = ThreadSummary(
        threadId: 'unknown',
        title: 'Unknown',
        cwd: '/repo',
        activeSegmentId: 'seg_1',
        activeEngineId: 'agy',
        status: 'running',
        latestSeq: 1,
        createdAt: 1,
        updatedAt: 2,
      );

      expect(ctrl.supportsServerQueueFor(orcaThread), isTrue);
      expect(ctrl.supportsAsyncQuestionsFor(orcaThread), isTrue);
      expect(ctrl.supportsServerQueueFor(acpThread), isFalse);
      expect(ctrl.supportsAsyncQuestionsFor(acpThread), isFalse);
      expect(ctrl.supportsServerQueueFor(unknownThread), isFalse);
      expect(ctrl.supportsAsyncQuestionsFor(unknownThread), isFalse);
    });

    testWidgets('highlights only waiting_permission pane with interactionAskForeground border and badge',
        (tester) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final hostStore = HostStore(InMemoryKeyValueStore());
      const host = HostProfile(
        daemonId: 'd_mp_wait',
        daemonName: 'MP Wait',
        url: 'ws://127.0.0.1:8765/ws',
        daemonIdentityPub: 'pub_mp_wait',
        addedAt: 1000,
      );
      await hostStore.saveHost(host);

      const allNative = _allNative;
      final caps = BackendCapabilitiesSnapshot(
        schemaVersion: 1,
        backendId: 'acp',
        displayName: 'ACP',
        continuityMode: BackendContinuityMode.headlessLocal,
        protocolSummary: 'stdio',
        deleteSemantics: ThreadDeleteSemantics.delete,
        capabilities: allNative,
      );

      final ctrl = SessionController(
        hostStore: hostStore,
        clientFactory: (opts) => _Phase2BFakeClient(opts, caps: caps, waitingThreadIndex: 1),
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize(autoConnect: false);
      await ctrl.connectSavedHost(host);

      final t0 = ctrl.threads[0].threadId;
      final t1 = ctrl.threads[1].threadId;
      final promptCtrl = TextEditingController();
      addTearDown(promptCtrl.dispose);

      await tester.pumpWidget(MaterialApp(
        theme: buildKiteonTheme(Brightness.light),
        home: Scaffold(
          body: MultiPaneCockpitWorkspace(
            controller: ctrl,
            promptController: promptCtrl,
            strings: sEn,
            mode: MultiPaneLayoutMode.split2,
            paneSlots: [t0, t1],
            focusedPaneIndex: 0,
            replyExpanded: true,
            onReplyExpandedChanged: (_) {},
            leftOffsetPx: 0,
            onFocusPane: (_) {},
            onToggleMaximize: (_) {},
            onClosePane: (_) {},
            onSwapPaneThread: (_) {},
            onCreateThreadForPane: (_) {},
            onInspectDiff: (_, __, {initialPath}) {},
            onInspectSubagent: (_, __) {},
            onInspectPlan: (_, __, ___) {},
          ),
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('multi_pane_needs_input_0')), findsNothing);
      expect(find.byKey(const Key('multi_pane_needs_input_1')), findsOneWidget);
      expect(find.text('Needs input'), findsOneWidget);

      final box1 = tester.widget<DecoratedBox>(find.byKey(const Key('multi_pane_cell_1')));
      final border1 = (box1.decoration as BoxDecoration).border! as Border;
      expect(border1.top.color, AppThemeSpec.light.colors.interactionAskForeground);
      expect(border1.top.width, 1.5);
    });
  });
}
