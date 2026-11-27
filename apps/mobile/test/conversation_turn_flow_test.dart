import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/ui/conversation_pane.dart';
import 'package:kiteon_mobile/ui/conversation_turn_model.dart';
import 'package:kiteon_mobile/ui/conversation_turn_widgets.dart';

class _TurnFlowFakeClient extends KiteonClient {
  _TurnFlowFakeClient(super.options);

  final _eventsCtrl = StreamController<EventRecord>.broadcast();
  final _syncCtrl = StreamController<SyncBatch>.broadcast();
  final _threadUpdatesCtrl = StreamController<ThreadSummary>.broadcast();
  final _threadDeletesCtrl = StreamController<String>.broadcast();
  final _engineUpdatesCtrl = StreamController<EngineCatalog>.broadcast();
  final _stateCtrl = StreamController<KiteonConnectionState>.broadcast();

  bool _connected = false;
  late ThreadSummary thread;
  List<EventRecord> initialEvents = const [];
  final Map<String, ({ThreadSummary thread, List<EventRecord> events, List<PendingPermission> perms})> multiThreads = {};

  @override
  Stream<EventRecord> get events => _eventsCtrl.stream;
  @override
  Stream<SyncBatch> get syncBatches => _syncCtrl.stream;
  @override
  Stream<ThreadSummary> get threadUpdates => _threadUpdatesCtrl.stream;
  @override
  Stream<String> get threadDeletes => _threadDeletesCtrl.stream;
  @override
  Stream<EngineCatalog> get engineUpdates => _engineUpdatesCtrl.stream;
  @override
  Stream<KiteonConnectionState> get connectionStates => _stateCtrl.stream;
  @override
  KiteonConnectionState get connectionState =>
      _connected ? KiteonConnectionState.connected : KiteonConnectionState.disconnected;
  @override
  bool get isConnected => _connected;

  @override
  Future<ServerReadyInfo> connect() async {
    _connected = true;
    _stateCtrl.add(KiteonConnectionState.connected);
    return const ServerReadyInfo(
      daemonId: 'd_flow',
      daemonName: 'Flow Host',
      paired: true,
    );
  }

  @override
  Future<List<ThreadSummary>> listThreads() async =>
      multiThreads.isNotEmpty ? multiThreads.values.map((e) => e.thread).toList(growable: false) : [thread];

  @override
  Future<EngineCatalog> listEngines() async => const EngineCatalog(
        engines: [EngineDescriptor(id: 'agy', name: 'Antigravity', isDefault: true)],
        defaultEngineId: 'agy',
      );

  @override
  Future<SyncBatch> subscribeThread(String threadId, {int afterSeq = 0}) async {
    final entry = multiThreads[threadId];
    final t = entry?.thread ?? thread;
    final evs = entry?.events ?? initialEvents;
    final perms = entry?.perms ?? const <PendingPermission>[];
    final batch = SyncBatch(
      threadId: threadId,
      thread: t,
      segments: const [],
      latestSeq: evs.isEmpty ? 0 : evs.last.seq,
      events: evs,
      pendingPermissions: perms,
      config: const SessionConfigSnapshot(),
    );
    _syncCtrl.add(batch);
    return batch;
  }

  void pushEvent(EventRecord ev) {
    _eventsCtrl.add(ev);
    if (ev.kind == 'turn_completed') {
      thread = ThreadSummary(
        threadId: thread.threadId,
        title: thread.title,
        cwd: thread.cwd,
        activeSegmentId: thread.activeSegmentId,
        activeEngineId: thread.activeEngineId,
        status: 'idle',
        latestSeq: ev.seq,
        createdAt: thread.createdAt,
        updatedAt: ev.ts,
      );
      _threadUpdatesCtrl.add(thread);
    } else if (ev.kind == 'error') {
      thread = ThreadSummary(
        threadId: thread.threadId,
        title: thread.title,
        cwd: thread.cwd,
        activeSegmentId: thread.activeSegmentId,
        activeEngineId: thread.activeEngineId,
        status: 'error',
        latestSeq: ev.seq,
        createdAt: thread.createdAt,
        updatedAt: ev.ts,
      );
      _threadUpdatesCtrl.add(thread);
    }
  }

  @override
  Future<void> disconnect() async {
    _connected = false;
    _stateCtrl.add(KiteonConnectionState.disconnected);
  }

  @override
  Future<void> dispose() async {
    await disconnect();
    await _eventsCtrl.close();
    await _syncCtrl.close();
    await _threadUpdatesCtrl.close();
    await _threadDeletesCtrl.close();
    await _engineUpdatesCtrl.close();
    await _stateCtrl.close();
  }
}

void main() {
  group('ADR 0004 pure turn-grouping & tool-grouping model', () {
    test('projects user prompts, dividers, and contiguous turns with stable keys and durations', () {
      final state = ThreadTimelineState(threadId: 't1');
      const base = 1700000000000;
      state.applyEvent(const EventRecord(
        seq: 1,
        ts: base,
        threadId: 't1',
        segmentId: 'seg1',
        kind: 'segment_started',
        payload: {'engineId': 'agy'},
      ));
      state.applyEvent(const EventRecord(
        seq: 2,
        ts: base + 1000,
        threadId: 't1',
        segmentId: 'seg1',
        kind: 'user_message',
        payload: {'text': 'Inspect and fix calc.js'},
      ));
      state.applyEvent(const EventRecord(
        seq: 3,
        ts: base + 2000,
        threadId: 't1',
        segmentId: 'seg1',
        kind: 'thought_chunk',
        payload: {'text': 'Checking calc.js first.'},
      ));
      state.applyEvent(const EventRecord(
        seq: 4,
        ts: base + 6000,
        threadId: 't1',
        segmentId: 'seg1',
        kind: 'tool_call',
        payload: {'toolCallId': 'r1', 'kind': 'read', 'title': 'Read calc.js', 'status': 'completed'},
      ));
      state.applyEvent(const EventRecord(
        seq: 5,
        ts: base + 8000,
        threadId: 't1',
        segmentId: 'seg1',
        kind: 'tool_call',
        payload: {'toolCallId': 'r2', 'kind': 'search', 'title': 'Search tests', 'status': 'completed'},
      ));
      state.applyEvent(const EventRecord(
        seq: 6,
        ts: base + 12000,
        threadId: 't1',
        segmentId: 'seg1',
        kind: 'message_chunk',
        payload: {'text': 'All fixed.'},
      ));
      state.applyEvent(const EventRecord(
        seq: 7,
        ts: base + 15000,
        threadId: 't1',
        segmentId: 'seg1',
        kind: 'turn_completed',
        payload: {'stopReason': 'end_turn'},
      ));

      final items = buildConversationDisplayItems(state.entries, threadIsRunning: false);
      expect(items.length, equals(3));
      expect(items[0], isA<SegmentDividerDisplayItem>());
      expect(items[1], isA<UserMessageDisplayItem>());
      expect(items[2], isA<TurnWorkDisplayItem>());

      final turn = items[2] as TurnWorkDisplayItem;
      expect(turn.turnKey, equals('turn_u_usr_2'));
      expect(turn.hasCollapsibleWork, isTrue);
      expect(turn.defaultOpen, isFalse);
      expect(turn.durationMs, equals(14000));
      expect(turn.visibleReply?.entry.text, equals('All fixed.'));
      // Reasoning entry thoughtEndedAt was stamped when tool_call r1 arrived at base + 6000
      expect(turn.entries.first.entry.thoughtEndedAt, equals(base + 6000));

      // Consecutive read + search tools merge into one Explore group
      final units = buildTurnWorkUnits(turn.entries);
      expect(units.length, equals(3)); // reasoning, ToolGroup(explore x2), final message
      expect(units[1], isA<ToolGroupWorkUnit>());
      final group = units[1] as ToolGroupWorkUnit;
      expect(group.kind, equals(ToolGroupKind.explore));
      expect(group.items.length, equals(2));
    });

    test('never merges file-edit tools or failed tools; pure Q&A omits collapsible turn bar', () {
      final entries = [
        const TimelineEntry(id: 'u1', seq: 1, kind: TimelineEntryKind.userMessage, text: 'Hi', ts: 1000),
        const TimelineEntry(
          id: 'a1',
          seq: 2,
          kind: TimelineEntryKind.assistantTurn,
          text: 'Hello!',
          stopReason: 'end_turn',
          ts: 1200,
          completedAt: 1500,
        ),
        const TimelineEntry(id: 'u2', seq: 3, kind: TimelineEntryKind.userMessage, text: 'Edit and test', ts: 2000),
        const TimelineEntry(
          id: 't1',
          seq: 4,
          kind: TimelineEntryKind.toolCall,
          title: 'Run npm test',
          toolKind: 'execute',
          status: 'completed',
        ),
        const TimelineEntry(
          id: 't2',
          seq: 5,
          kind: TimelineEntryKind.toolCall,
          title: 'Run flutter test',
          toolKind: 'execute',
          status: 'failed',
        ),
        const TimelineEntry(
          id: 't3',
          seq: 6,
          kind: TimelineEntryKind.toolCall,
          title: 'Edit a.dart',
          toolKind: 'edit',
          status: 'completed',
          diffs: [DiffContent(path: 'a.dart', oldText: 'a', newText: 'b')],
        ),
      ];

      final items = buildConversationDisplayItems(entries, threadIsRunning: false);
      final qaTurn = items[1] as TurnWorkDisplayItem;
      expect(qaTurn.hasCollapsibleWork, isFalse);

      final failTurn = items[3] as TurnWorkDisplayItem;
      expect(failTurn.hasError, isTrue);
      expect(failTurn.defaultOpen, isTrue);

      final units = buildTurnWorkUnits(failTurn.entries);
      // t1 (terminal ok), t2 (failed -> not grouped), t3 (diff -> not grouped)
      expect(units.length, equals(3));
      expect(units.every((u) => u is EntryWorkUnit), isTrue);
    });

    test('clipHeadSafe preserves trailing text without splitting UTF-16 emoji surrogate pairs', () {
      final raw = 'prefix text \u{1F680}\u{1F525} latest thinking token';
      final clipped = clipHeadSafe(raw, 24);
      expect(clipped.startsWith('…'), isTrue);
      expect(clipped.endsWith('latest thinking token'), isTrue);
      // Verify no lone surrogate code units exist
      for (var i = 0; i < clipped.length; i++) {
        final cu = clipped.codeUnitAt(i);
        if (cu >= 0xD800 && cu <= 0xDBFF) {
          expect(i + 1 < clipped.length, isTrue);
          final low = clipped.codeUnitAt(i + 1);
          expect(low >= 0xDC00 && low <= 0xDFFF, isTrue);
          i += 1;
        } else {
          expect(cu >= 0xDC00 && cu <= 0xDFFF, isFalse);
        }
      }
    });
  });

  group('ADR 0004 widget behaviors', () {
    testWidgets(
      'running turn expands live -> auto-collapses on turn_completed leaving final reply + diffs',
      (tester) async {
        final kv = InMemoryKeyValueStore();
        final hostStore = HostStore(kv);
        await hostStore.saveHost(
          const HostProfile(
            daemonId: 'd_flow',
            daemonIdentityPub: 'flow_pub_key_12345678901234567890123456789012',
            daemonName: 'Flow Host',
            url: 'ws://127.0.0.1:8765/ws',
            addedAt: 1,
          ),
        );

        late _TurnFlowFakeClient fakeClient;
        const base = 1700000100000;
        final controller = SessionController(
          hostStore: hostStore,
          clientFactory: (opts) {
            fakeClient = _TurnFlowFakeClient(opts)
              ..thread = const ThreadSummary(
                threadId: 'thr_live',
                title: 'Live turn test',
                cwd: '/ws',
                activeSegmentId: 'seg1',
                activeEngineId: 'agy',
                status: 'running',
                latestSeq: 5,
                createdAt: base,
                updatedAt: base + 5000,
              )
              ..initialEvents = const [
                EventRecord(
                  seq: 1,
                  ts: base,
                  threadId: 'thr_live',
                  segmentId: 'seg1',
                  kind: 'user_message',
                  payload: {'text': 'Optimize parser'},
                ),
                EventRecord(
                  seq: 2,
                  ts: base + 500,
                  threadId: 'thr_live',
                  segmentId: 'seg1',
                  kind: 'thought_chunk',
                  payload: {'text': 'Analyzing parser bottlenecks line by line.'},
                ),
                EventRecord(
                  seq: 3,
                  ts: base + 1500,
                  threadId: 'thr_live',
                  segmentId: 'seg1',
                  kind: 'tool_call',
                  payload: {'toolCallId': 'r1', 'kind': 'read', 'title': 'Read parser.dart', 'status': 'completed'},
                ),
                EventRecord(
                  seq: 4,
                  ts: base + 2000,
                  threadId: 'thr_live',
                  segmentId: 'seg1',
                  kind: 'tool_call',
                  payload: {'toolCallId': 'r2', 'kind': 'read', 'title': 'Read lexer.dart', 'status': 'completed'},
                ),
                EventRecord(
                  seq: 5,
                  ts: base + 3000,
                  threadId: 'thr_live',
                  segmentId: 'seg1',
                  kind: 'tool_call',
                  payload: {
                    'toolCallId': 'e1',
                    'kind': 'edit',
                    'title': 'Edit parser.dart',
                    'status': 'completed',
                    'diffs': [
                      {'path': 'parser.dart', 'oldText': 'var x = 1;', 'newText': 'const x = 1;'},
                    ],
                  },
                ),
              ];
            return fakeClient;
          },
        );
        final promptCtrl = TextEditingController();
        addTearDown(() {
          controller.dispose();
          promptCtrl.dispose();
        });

        await controller.initialize();
        expect(await controller.connectSavedHost(controller.savedHosts.single), isTrue);
        await controller.selectThread('thr_live');

        await tester.pumpWidget(
          MaterialApp(
            theme: buildKiteonTheme(Brightness.light),
            home: Scaffold(
              body: ListenableBuilder(
                listenable: controller,
                builder: (_, __) => ConversationPane(
                  controller: controller,
                  promptController: promptCtrl,
                  strings: const KiteonStrings(false),
                  showBackButton: true,
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));

        // While running: turn is expanded -> reasoning row, Explored x2 group, and edit diff are visible; no Card boxes!
        expect(find.byKey(const Key('turn_bar_toggle_turn_u_usr_1')), findsOneWidget);
        expect(find.byKey(const Key('reasoning_toggle_asst_2')), findsOneWidget);
        expect(find.byKey(const Key('tool_group_explore_r1')), findsOneWidget);
        expect(find.text('Explored · 2 items'), findsOneWidget);
        expect(find.byKey(const Key('open_full_diff_parser.dart')), findsOneWidget);
        // Zero Card wrappers around assistant turns or tool rows
        expect(find.byType(Card), findsNothing);

        // Emit final assistant prose and complete turn -> auto-collapses intermediate reasoning & explore group!
        fakeClient.pushEvent(const EventRecord(
          seq: 6,
          ts: base + 5000,
          threadId: 'thr_live',
          segmentId: 'seg1',
          kind: 'message_chunk',
          payload: {'text': 'Replaced mutable variable with const.'},
        ));
        fakeClient.pushEvent(const EventRecord(
          seq: 7,
          ts: base + 6000,
          threadId: 'thr_live',
          segmentId: 'seg1',
          kind: 'turn_completed',
          payload: {'stopReason': 'end_turn'},
        ));
        await tester.pumpAndSettle();

        // Intermediate reasoning & explore group are now hidden inside the collapsed turn bar
        expect(find.byKey(const Key('reasoning_toggle_asst_2')), findsNothing);
        expect(find.byKey(const Key('tool_group_explore_r1')), findsNothing);
        // Final prose + file diff + Worked 6s header + turn-tail copy button stay visible!
        expect(find.textContaining('Worked 6s'), findsOneWidget);
        expect(find.textContaining('Replaced mutable variable with const.', findRichText: true), findsOneWidget);
        expect(find.byKey(const Key('open_full_diff_parser.dart')), findsOneWidget);
        expect(find.byKey(const Key('copy_reply_asst_6')), findsOneWidget);

        // Tapping turn bar expands full chronological replay again
        await tester.tap(find.byKey(const Key('turn_bar_toggle_turn_u_usr_1')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('reasoning_toggle_asst_2')), findsOneWidget);
        expect(find.byKey(const Key('tool_group_explore_r1')), findsOneWidget);

        // Expanding Explored group reveals individual read tool rows
        await tester.tap(find.byKey(const Key('tool_group_explore_r1')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('tool_row_r1')), findsOneWidget);
        expect(find.byKey(const Key('tool_row_r2')), findsOneWidget);

        // Verify dark mode renders LightAnchorUserBubble cleanly with zero paint exceptions
        await tester.pumpWidget(
          MaterialApp(
            theme: buildKiteonTheme(Brightness.dark),
            home: Scaffold(
              body: ListenableBuilder(
                listenable: controller,
                builder: (_, __) => ConversationPane(
                  controller: controller,
                  promptController: promptCtrl,
                  strings: const KiteonStrings(true),
                  showBackButton: true,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(LightAnchorUserBubble), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('failed tool auto-expands locations and error turn stays expanded on completion', (tester) async {
      final kv = InMemoryKeyValueStore();
      final hostStore = HostStore(kv);
      await hostStore.saveHost(
        const HostProfile(
          daemonId: 'd_err',
          daemonIdentityPub: 'err_pub_key_123456789012345678901234567890123',
          daemonName: 'Err Host',
          url: 'ws://127.0.0.1:8765/ws',
          addedAt: 1,
        ),
      );
      const base = 1700000200000;
      final controller = SessionController(
        hostStore: hostStore,
        clientFactory: (opts) => _TurnFlowFakeClient(opts)
          ..thread = const ThreadSummary(
            threadId: 'thr_err',
            title: 'Error turn test',
            cwd: '/ws',
            activeSegmentId: 'seg1',
            activeEngineId: 'agy',
            status: 'idle',
            latestSeq: 4,
            createdAt: base,
            updatedAt: base + 3000,
          )
          ..initialEvents = const [
            EventRecord(
              seq: 1,
              ts: base,
              threadId: 'thr_err',
              segmentId: 'seg1',
              kind: 'user_message',
              payload: {'text': 'Run failing suite'},
            ),
            EventRecord(
              seq: 2,
              ts: base + 500,
              threadId: 'thr_err',
              segmentId: 'seg1',
              kind: 'tool_call',
              payload: {
                'toolCallId': 'fail_1',
                'kind': 'execute',
                'title': 'Run flutter test',
                'status': 'failed',
                'locations': ['test/broken_test.dart'],
              },
            ),
            EventRecord(
              seq: 3,
              ts: base + 1500,
              threadId: 'thr_err',
              segmentId: 'seg1',
              kind: 'message_chunk',
              payload: {'text': 'Test failed with exit code 1.'},
            ),
            EventRecord(
              seq: 4,
              ts: base + 2000,
              threadId: 'thr_err',
              segmentId: 'seg1',
              kind: 'turn_completed',
              payload: {'stopReason': 'end_turn'},
            ),
          ],
      );
      final promptCtrl = TextEditingController();
      addTearDown(() {
        controller.dispose();
        promptCtrl.dispose();
      });

      await controller.initialize();
      expect(await controller.connectSavedHost(controller.savedHosts.single), isTrue);
      await controller.selectThread('thr_err');

      await tester.pumpWidget(
        MaterialApp(
          theme: buildKiteonTheme(Brightness.light),
          home: Scaffold(
            body: ListenableBuilder(
              listenable: controller,
              builder: (_, __) => ConversationPane(
                controller: controller,
                promptController: promptCtrl,
                strings: const KiteonStrings(false),
                showBackButton: true,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Failed tool kept the whole turn expanded AND auto-expanded the failed tool's details!
      expect(find.byKey(const Key('tool_row_fail_1')), findsOneWidget);
      expect(find.byKey(const Key('tool_locations_fail_1')), findsOneWidget);
      expect(find.text('Failed'), findsOneWidget);
      // P2-4: Failed execute tool keeps its terminal icon instead of falling back to wrench
      expect(find.byIcon(Icons.terminal_outlined), findsOneWidget);
    });

    testWidgets(
      'Flash review regressions (P1-1..P1-4, P2-1..P2-6): manual live collapse, dual-pane turn_u_usr_2 isolation, search reveal of group & reasoning, error duration, denied l10n, attachment anchor, and cross-segment toolCallId isolation',
      (tester) async {
        // P2-3 unit check: mid-turn error stamps thoughtEndedAt & completedAt on open assistantTurn
        final errState = ThreadTimelineState(threadId: 't_err_dur');
        errState.applyEvent(const EventRecord(
          seq: 1,
          ts: 1000,
          threadId: 't_err_dur',
          segmentId: 'seg1',
          kind: 'thought_chunk',
          payload: {'text': 'Thinking before crash'},
        ));
        errState.applyEvent(const EventRecord(
          seq: 2,
          ts: 5000,
          threadId: 't_err_dur',
          segmentId: 'seg1',
          kind: 'error',
          payload: {'message': 'Boom'},
        ));
        expect(errState.entries.first.thoughtEndedAt, equals(5000));
        expect(errState.entries.first.completedAt, equals(5000));

        // P2-4 unit check: case-insensitive localized denied/rejected statuses
        expect(const KiteonStrings(true).localizeToolStatus('DENIED'), equals('已拒绝'));
        expect(const KiteonStrings(false).localizeToolStatus('rejected'), equals('Denied'));

        // P1-1 + P1-2 + P1-4 + P2-1 + P2-6 widget checks
        final kv = InMemoryKeyValueStore();
        final hostStore = HostStore(kv);
        await hostStore.saveHost(
          const HostProfile(
            daemonId: 'd_flow',
            daemonIdentityPub: 'flow_pub_key_12345678901234567890123456789012',
            daemonName: 'Flow Host',
            url: 'ws://127.0.0.1:8765/ws',
            addedAt: 1,
          ),
        );

        const base = 1700000300000;
        late _TurnFlowFakeClient fakeClient;
        final controller = SessionController(
          hostStore: hostStore,
          clientFactory: (opts) {
            fakeClient = _TurnFlowFakeClient(opts);
            // Thread A: running turn with usr_2 that user manually collapses while running,
            // plus two consecutive terminal commands and an error at the end -> manual collapse wins!
            final thrA = const ThreadSummary(
              threadId: 'thr_a',
              title: 'Thread A',
              cwd: '/ws/a',
              activeSegmentId: 'seg_a',
              activeEngineId: 'agy',
              status: 'running',
              latestSeq: 5,
              createdAt: base,
              updatedAt: base + 4000,
            );
            final evsA = const <EventRecord>[
              EventRecord(seq: 1, ts: base, threadId: 'thr_a', segmentId: 'seg_a', kind: 'segment_started', payload: {'engineId': 'agy'}),
              EventRecord(
                seq: 2,
                ts: base + 100,
                threadId: 'thr_a',
                segmentId: 'seg_a',
                kind: 'user_message',
                payload: {
                  'text': '',
                  'attachments': [
                    {'mimeType': 'image/png', 'fileName': 'shot.png', 'sizeBytes': 2048},
                  ],
                },
              ),
              EventRecord(seq: 3, ts: base + 500, threadId: 'thr_a', segmentId: 'seg_a', kind: 'thought_chunk', payload: {'text': 'SecretNeedle inside reasoning'}),
              EventRecord(seq: 4, ts: base + 1000, threadId: 'thr_a', segmentId: 'seg_a', kind: 'tool_call', payload: {'toolCallId': 'sh1', 'kind': 'execute', 'title': 'Run dart analyze', 'status': 'completed'}),
              EventRecord(seq: 5, ts: base + 1500, threadId: 'thr_a', segmentId: 'seg_a', kind: 'tool_call', payload: {'toolCallId': 'sh2', 'kind': 'execute', 'title': 'Run SpecialTermCmd', 'status': 'completed'}),
            ];

            // Thread B: ALSO starts with usr_2 (`turn_u_usr_2`), has an errored completed turn + repeated toolCallId across 2 segments!
            final thrB = const ThreadSummary(
              threadId: 'thr_b',
              title: 'Thread B',
              cwd: '/ws/b',
              activeSegmentId: 'seg_b2',
              activeEngineId: 'zcode',
              status: 'idle',
              latestSeq: 8,
              createdAt: base,
              updatedAt: base + 8000,
            );
            final evsB = const <EventRecord>[
              EventRecord(seq: 1, ts: base, threadId: 'thr_b', segmentId: 'seg_b1', kind: 'segment_started', payload: {'engineId': 'agy'}),
              EventRecord(seq: 2, ts: base + 100, threadId: 'thr_b', segmentId: 'seg_b1', kind: 'user_message', payload: {'text': 'Run checks'}),
              EventRecord(seq: 3, ts: base + 500, threadId: 'thr_b', segmentId: 'seg_b1', kind: 'tool_call', payload: {'toolCallId': 'dup_id', 'kind': 'read', 'title': 'Read one.dart', 'status': 'completed', 'locations': ['one.dart']}),
              EventRecord(seq: 4, ts: base + 1000, threadId: 'thr_b', segmentId: 'seg_b1', kind: 'error', payload: {'message': 'Thread B failure must stay visible'}),
              EventRecord(seq: 5, ts: base + 2000, threadId: 'thr_b', segmentId: 'seg_b2', kind: 'segment_started', payload: {'engineId': 'zcode', 'previousEngineId': 'agy', 'handoff': true}),
              EventRecord(seq: 6, ts: base + 2100, threadId: 'thr_b', segmentId: 'seg_b2', kind: 'user_message', payload: {'text': 'Continue'}),
              EventRecord(seq: 7, ts: base + 2500, threadId: 'thr_b', segmentId: 'seg_b2', kind: 'tool_call', payload: {'toolCallId': 'dup_id', 'kind': 'read', 'title': 'Read two.dart', 'status': 'completed', 'locations': ['two.dart']}),
              EventRecord(seq: 8, ts: base + 3000, threadId: 'thr_b', segmentId: 'seg_b2', kind: 'turn_completed', payload: {'stopReason': 'end_turn'}),
            ];

            fakeClient.thread = thrA;
            fakeClient.multiThreads['thr_a'] = (thread: thrA, events: evsA, perms: const []);
            fakeClient.multiThreads['thr_b'] = (thread: thrB, events: evsB, perms: const []);
            return fakeClient;
          },
        );
        final promptCtrl = TextEditingController();
        addTearDown(() {
          controller.dispose();
          promptCtrl.dispose();
        });

        await controller.initialize();
        expect(await controller.connectSavedHost(controller.savedHosts.single), isTrue);
        await controller.selectThread('thr_a');

        await tester.pumpWidget(
          MaterialApp(
            theme: buildKiteonTheme(Brightness.light),
            home: Scaffold(
              body: ListenableBuilder(
                listenable: controller,
                builder: (_, __) => ConversationPane(
                  controller: controller,
                  promptController: promptCtrl,
                  strings: const KiteonStrings(false),
                  showBackButton: false,
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));

        // P2-6: Attachment-only user message STILL renders the brandAccent left anchor bar
        expect(find.byKey(const Key('user_anchor_bar_usr_2')), findsOneWidget);
        // Terminal x2 group renders while running
        expect(find.text('Terminal · 2 commands'), findsOneWidget);

        // Manually collapse the running turn -> stays collapsed even after completion (even with no final prose!)
        await tester.tap(find.byKey(const Key('turn_bar_toggle_turn_u_usr_2')));
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.byKey(const Key('tool_group_terminal_sh1')), findsNothing);

        fakeClient.pushEvent(const EventRecord(
          seq: 6,
          ts: base + 3000,
          threadId: 'thr_a',
          segmentId: 'seg_a',
          kind: 'turn_completed',
          payload: {'stopReason': 'end_turn'},
        ));
        await tester.pumpAndSettle();
        // Still collapsed because user manually collapsed while running!
        expect(find.byKey(const Key('tool_group_terminal_sh1')), findsNothing);

        // P1-2 + P1-3: Searching for 'SpecialTermCmd' inside the collapsed turn + collapsed Terminal group reveals it!
        await tester.tap(find.byKey(const Key('toggle_search_btn')));
        await tester.pumpAndSettle();
        await tester.enterText(find.byKey(const Key('conv_search_field')), 'SpecialTermCmd');
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('tool_row_sh2')), findsOneWidget);

        // Searching for 'SecretNeedle' inside reasoning reveals reasoning_body_asst_3 directly!
        await tester.enterText(find.byKey(const Key('conv_search_field')), 'SecretNeedle');
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('reasoning_body_asst_3')), findsOneWidget);

        // Closing search restores user's collapsed preference cleanly
        await tester.tap(find.byKey(const Key('conv_search_close_btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('reasoning_body_asst_3')), findsNothing);
        expect(find.byKey(const Key('tool_group_terminal_sh1')), findsNothing);

        // P1-1: Switch directly in mounted ConversationPane to Thread B (which ALSO has turn_u_usr_2!)
        // Thread A's manual collapse MUST NOT hide Thread B's errored turn_u_usr_2!
        await controller.selectThread('thr_b');
        await tester.pumpAndSettle();
        expect(find.text('Thread B failure must stay visible'), findsOneWidget);
        // Tool-only turn in segment 2 also defaults expanded!
        expect(find.text('Read one.dart'), findsOneWidget);
        expect(find.text('Read two.dart'), findsOneWidget);

        // P2-1: Repeated toolCallId ('dup_id') across seg_b1 and seg_b2 toggle independently!
        expect(find.text('one.dart'), findsNothing);
        expect(find.text('two.dart'), findsNothing);
        await tester.tap(find.text('Read one.dart'));
        await tester.pumpAndSettle();
        expect(find.text('one.dart'), findsOneWidget);
        expect(find.text('two.dart'), findsNothing);
      },
    );
  });
}
