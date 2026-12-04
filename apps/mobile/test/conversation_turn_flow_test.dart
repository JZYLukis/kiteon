import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/app_lock.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/state/ui_prefs.dart';
import 'package:kiteon_mobile/ui/conversation_pane.dart';
import 'package:kiteon_mobile/ui/conversation_turn_model.dart';
import 'package:kiteon_mobile/ui/conversation_turn_widgets.dart';
import 'package:kiteon_mobile/ui/diff_viewer_page.dart';
import 'package:kiteon_mobile/ui/inline_diff_preview.dart';
import 'package:kiteon_mobile/ui/settings_page.dart';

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
  final Map<
      String,
      ({
        ThreadSummary thread,
        List<EventRecord> events,
        List<PendingPermission> perms
      })> multiThreads = {};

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
  KiteonConnectionState get connectionState => _connected
      ? KiteonConnectionState.connected
      : KiteonConnectionState.disconnected;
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
  Future<List<ThreadSummary>> listThreads() async => multiThreads.isNotEmpty
      ? multiThreads.values.map((e) => e.thread).toList(growable: false)
      : [thread];

  @override
  Future<EngineCatalog> listEngines() async => const EngineCatalog(
        engines: [
          EngineDescriptor(id: 'agy', name: 'Antigravity', isDefault: true)
        ],
        defaultEngineId: 'agy',
      );

  @override
  Future<SyncBatch> subscribeThread(String threadId,
      {int afterSeq = 0, String? syncEpoch}) async {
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

Future<
        ({
          SessionController controller,
          _TurnFlowFakeClient client,
          TextEditingController prompt,
          int nextSeq
        })>
    _createFollowFixture(WidgetTester tester,
        {int completedTurns = 12, bool followStreamingOutput = true}) async {
  final kv = InMemoryKeyValueStore();
  final hostStore = HostStore(kv);
  await hostStore.saveHost(
    const HostProfile(
      daemonId: 'd_follow',
      daemonIdentityPub: 'follow_pub_key_12345678901234567890123456789012',
      daemonName: 'Follow Host',
      url: 'ws://127.0.0.1:8765/ws',
      addedAt: 1,
    ),
  );

  const base = 1700000400000;
  final events = <EventRecord>[];
  var seq = 0;
  for (var i = 0; i < completedTurns; i++) {
    events
      ..add(EventRecord(
        seq: ++seq,
        ts: base + (i * 3000),
        threadId: 'thr_follow',
        segmentId: 'seg_follow',
        kind: 'user_message',
        payload: {
          'text': 'Question $i: inspect the parser and summarize the result.'
        },
      ))
      ..add(EventRecord(
        seq: ++seq,
        ts: base + (i * 3000) + 500,
        threadId: 'thr_follow',
        segmentId: 'seg_follow',
        kind: 'message_chunk',
        payload: {
          'text': 'Answer $i\n\nThe parser is correct.\n\nAll checks passed.'
        },
      ))
      ..add(EventRecord(
        seq: ++seq,
        ts: base + (i * 3000) + 1000,
        threadId: 'thr_follow',
        segmentId: 'seg_follow',
        kind: 'turn_completed',
        payload: {'stopReason': 'end_turn'},
      ));
  }
  events.add(EventRecord(
    seq: ++seq,
    ts: base + (completedTurns * 3000),
    threadId: 'thr_follow',
    segmentId: 'seg_follow',
    kind: 'user_message',
    payload: {'text': 'Start a long streaming answer.'},
  ));

  final thread = ThreadSummary(
    threadId: 'thr_follow',
    title: 'Follow test',
    cwd: '/ws',
    activeSegmentId: 'seg_follow',
    activeEngineId: 'agy',
    status: 'running',
    latestSeq: seq,
    createdAt: base,
    updatedAt: base + (completedTurns * 3000),
  );
  late _TurnFlowFakeClient fakeClient;
  final controller = SessionController(
    hostStore: hostStore,
    clientFactory: (opts) {
      fakeClient = _TurnFlowFakeClient(opts)
        ..thread = thread
        ..initialEvents = List<EventRecord>.unmodifiable(events);
      return fakeClient;
    },
  );
  final prompt = TextEditingController();
  await controller.initialize();
  expect(
      await controller.connectSavedHost(controller.savedHosts.single), isTrue);
  await controller.selectThread(thread.threadId);

  tester.view.physicalSize = const Size(390, 520);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(
        body: ListenableBuilder(
          listenable: controller,
          builder: (_, __) => ConversationPane(
            controller: controller,
            promptController: prompt,
            strings: const KiteonStrings(false),
            showBackButton: true,
            followStreamingOutput: followStreamingOutput,
          ),
        ),
      ),
    ),
  );
  await _pumpFollowFrames(tester);
  return (
    controller: controller,
    client: fakeClient,
    prompt: prompt,
    nextSeq: seq + 1
  );
}

Future<void> _pumpFollowFrames(WidgetTester tester, [int frames = 12]) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  group('ADR 0004 pure turn-grouping & tool-grouping model', () {
    test(
        'projects user prompts, dividers, and contiguous turns with stable keys and durations',
        () {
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
        payload: {
          'toolCallId': 'r1',
          'kind': 'read',
          'title': 'Read calc.js',
          'status': 'completed'
        },
      ));
      state.applyEvent(const EventRecord(
        seq: 5,
        ts: base + 8000,
        threadId: 't1',
        segmentId: 'seg1',
        kind: 'tool_call',
        payload: {
          'toolCallId': 'r2',
          'kind': 'search',
          'title': 'Search tests',
          'status': 'completed'
        },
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

      final items =
          buildConversationDisplayItems(state.entries, threadIsRunning: false);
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
      expect(units.length,
          equals(3)); // reasoning, ToolGroup(explore x2), final message
      expect(units[1], isA<ToolGroupWorkUnit>());
      final group = units[1] as ToolGroupWorkUnit;
      expect(group.kind, equals(ToolGroupKind.explore));
      expect(group.items.length, equals(2));

      final ungrouped = buildTurnWorkUnits(turn.entries, groupTools: false);
      expect(ungrouped.length, equals(4));
      expect(ungrouped.every((unit) => unit is EntryWorkUnit), isTrue);
    });

    test(
        'merges edits and failed tools by default, honors groupFailedTools=false, and omits turn bar for pure Q&A',
        () {
      final entries = [
        const TimelineEntry(
            id: 'u1',
            seq: 1,
            kind: TimelineEntryKind.userMessage,
            text: 'Hi',
            ts: 1000),
        const TimelineEntry(
          id: 'a1',
          seq: 2,
          kind: TimelineEntryKind.assistantTurn,
          text: 'Hello!',
          stopReason: 'end_turn',
          ts: 1200,
          completedAt: 1500,
        ),
        const TimelineEntry(
            id: 'u2',
            seq: 3,
            kind: TimelineEntryKind.userMessage,
            text: 'Edit and test',
            ts: 2000),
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
        const TimelineEntry(
          id: 't4',
          seq: 7,
          kind: TimelineEntryKind.toolCall,
          title: 'Edit a.dart',
          toolKind: 'edit',
          status: 'completed',
          diffs: [DiffContent(path: 'a.dart', oldText: 'c', newText: 'd')],
        ),
      ];

      final items =
          buildConversationDisplayItems(entries, threadIsRunning: false);
      final qaTurn = items[1] as TurnWorkDisplayItem;
      expect(qaTurn.hasCollapsibleWork, isFalse);

      final failTurn = items[3] as TurnWorkDisplayItem;
      expect(failTurn.hasError, isTrue);
      expect(failTurn.defaultOpen, isTrue);

      // Default (groupFailedTools: true): terminal + failed terminal + 2 edits merge into 1 group!
      final defaultUnits = buildTurnWorkUnits(failTurn.entries);
      expect(defaultUnits.length, equals(1));
      expect(defaultUnits.single, isA<ToolGroupWorkUnit>());
      final merged = defaultUnits.single as ToolGroupWorkUnit;
      expect(merged.items.length, equals(4));
      expect(merged.failedCount, equals(1));
      expect(merged.editedFileCount, equals(1));
      expect(merged.bucketCounts[ToolActionBucket.fileEdit], equals(2));
      expect(merged.bucketCounts[ToolActionBucket.terminal], equals(2));

      // Opt-out (groupFailedTools: false): t1 standalone, t2 failed standalone, t3+t4 pure edit group!
      final splitUnits =
          buildTurnWorkUnits(failTurn.entries, groupFailedTools: false);
      expect(splitUnits.length, equals(3));
      expect(splitUnits[0], isA<EntryWorkUnit>());
      expect(splitUnits[1], isA<EntryWorkUnit>());
      expect(splitUnits[2], isA<ToolGroupWorkUnit>());
      final editGroup = splitUnits[2] as ToolGroupWorkUnit;
      expect(editGroup.kind, equals(ToolGroupKind.edit));
      expect(editGroup.editedFileCount, equals(1));
      expect(editGroup.failedCount, equals(0));
      expect(
        formatToolGroupSummary(editGroup.bucketCounts, const KiteonStrings(true),
            editedFileCount: editGroup.editedFileCount),
        equals('编辑 1 个文件（2 处）'),
      );
      expect(
        formatToolGroupSummary(
            editGroup.bucketCounts, const KiteonStrings(false),
            editedFileCount: editGroup.editedFileCount),
        equals('Edited 1 file (2 edits)'),
      );
    });

    test(
        'clipHeadSafe preserves trailing text without splitting UTF-16 emoji surrogate pairs',
        () {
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
        'tool detail modes preserve failure, search, and manual overrides',
        (tester) async {
      Future<void> pumpTool({
        required ToolDetailsDisplayMode mode,
        String status = 'completed',
        bool? manualOpen,
        bool searchTarget = false,
      }) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildKiteonTheme(Brightness.light),
            home: Scaffold(
              body: QuietToolRow(
                entry: TimelineEntry(
                  id: 'edit_1',
                  seq: 1,
                  kind: TimelineEntryKind.toolCall,
                  title: 'edit: a.dart',
                  toolKind: 'edit',
                  status: status,
                  diffs: const [
                    DiffContent(path: 'a.dart', oldText: 'a', newText: 'b')
                  ],
                ),
                turnRunning: false,
                strings: const KiteonStrings(false),
                codeHighlightEnabled: true,
                toolDetailsDisplayMode: mode,
                isSearchTarget: searchTarget,
                manualOpen: manualOpen,
                cachedDiffTotals: (_) => (add: 1, del: 1),
                locationsFilter: (_, __) => const <String>[],
                onToggle: (_) {},
                onOpenFullDiff: (_) {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await pumpTool(mode: ToolDetailsDisplayMode.smart);
      expect(find.byKey(const Key('open_full_diff_a.dart')), findsNothing);

      await pumpTool(mode: ToolDetailsDisplayMode.expanded);
      expect(find.byKey(const Key('open_full_diff_a.dart')), findsOneWidget);

      await pumpTool(mode: ToolDetailsDisplayMode.expanded, manualOpen: false);
      expect(find.byKey(const Key('open_full_diff_a.dart')), findsNothing);

      await pumpTool(mode: ToolDetailsDisplayMode.smart, status: 'failed');
      expect(find.byKey(const Key('open_full_diff_a.dart')), findsOneWidget);

      await pumpTool(mode: ToolDetailsDisplayMode.collapsed, status: 'failed');
      expect(find.byKey(const Key('open_full_diff_a.dart')), findsNothing);

      await pumpTool(mode: ToolDetailsDisplayMode.smart, searchTarget: true);
      expect(find.byKey(const Key('open_full_diff_a.dart')), findsOneWidget);

      const group = ToolGroupWorkUnit(
        kind: ToolGroupKind.explore,
        bucketCounts: {ToolActionBucket.fileRead: 2},
        items: [
          IndexedTimelineEntry(
            index: 0,
            entry: TimelineEntry(
                id: 'r1',
                seq: 1,
                kind: TimelineEntryKind.toolCall,
                title: 'Read a',
                status: 'completed'),
          ),
          IndexedTimelineEntry(
            index: 1,
            entry: TimelineEntry(
                id: 'r2',
                seq: 2,
                kind: TimelineEntryKind.toolCall,
                title: 'Read b',
                status: 'completed'),
          ),
        ],
      );
      Future<void> pumpExpandedGroup(bool? manualOpen) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildKiteonTheme(Brightness.light),
            home: Scaffold(
              body: QuietToolGroupRow(
                unit: group,
                turnRunning: false,
                strings: const KiteonStrings(false),
                codeHighlightEnabled: true,
                toolDetailsDisplayMode: ToolDetailsDisplayMode.expanded,
                matchedEntryIndices: const {},
                activeSearchEntryIdx: -1,
                entryKeyResolver: (_, __) => GlobalKey(),
                cachedDiffTotals: (_) => (add: 0, del: 0),
                locationsFilter: (_, __) => const <String>[],
                manualOpen: manualOpen,
                toolOpenMap: const {},
                onToggleGroup: (_) {},
                onToggleTool: (_, __) {},
                onOpenFullDiff: (_) {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await pumpExpandedGroup(null);
      expect(find.byKey(const Key('tool_row_r1')), findsOneWidget);
      expect(find.byKey(const Key('tool_row_r2')), findsOneWidget);
      await pumpExpandedGroup(false);
      expect(find.byKey(const Key('tool_row_r1')), findsNothing);
      expect(find.byKey(const Key('tool_row_r2')), findsNothing);
    });

    testWidgets(
        'opening an already hydrated long conversation aligns to the latest entry on frame 1',
        (tester) async {
      final fixture = await _createFollowFixture(tester);
      addTearDown(() {
        fixture.controller.dispose();
        fixture.prompt.dispose();
      });

      final list = tester.widget<ListView>(find.byType(ListView).first);
      expect(list.reverse, isTrue);
      final position = list.controller!.position;
      expect(position.maxScrollExtent, greaterThan(0));
      expect(
        position.pixels,
        lessThanOrEqualTo(1.0),
        reason:
            'A hydrated thread must open directly at offset 0 (latest message) in reversed layout.',
      );
    });

    testWidgets(
        'streaming follows settled content growth and respects a later upward drag',
        (tester) async {
      final fixture = await _createFollowFixture(tester, completedTurns: 8);
      addTearDown(() {
        fixture.controller.dispose();
        fixture.prompt.dispose();
      });

      ScrollPosition outerPosition() => tester
          .widget<ListView>(find.byType(ListView).first)
          .controller!
          .position;
      outerPosition().jumpTo(0.0);
      await _pumpFollowFrames(tester);

      for (var i = 0; i < 12; i++) {
        fixture.client.pushEvent(EventRecord(
          seq: fixture.nextSeq + i,
          ts: 1700000500000 + (i * 50),
          threadId: 'thr_follow',
          segmentId: 'seg_follow',
          kind: 'message_chunk',
          payload: {
            'text': List.generate(20, (j) => 'Streaming chunk $i line $j')
                .join('\n')
          },
        ));
        await tester.pump(const Duration(milliseconds: 50));
      }
      await _pumpFollowFrames(tester);
      expect(
        outerPosition().pixels,
        lessThanOrEqualTo(1.0),
        reason:
            'Following must keep offset 0 pinned across AnimatedSize growth after the last seq notification.',
      );

      await tester.drag(find.byType(ListView).first, const Offset(0, 320));
      await _pumpFollowFrames(tester, 20);
      expect(outerPosition().pixels, greaterThan(80));
      expect(find.byKey(const Key('scroll_to_bottom_btn')), findsOneWidget);
      final readingOffset = outerPosition().pixels;
      final visibleReplyFinder = find.textContaining('Streaming chunk 11');
      expect(visibleReplyFinder, findsOneWidget);
      final visibleTopBefore = tester.getTopLeft(visibleReplyFinder).dy;

      fixture.client.pushEvent(EventRecord(
        seq: fixture.nextSeq + 12,
        ts: 1700000501000,
        threadId: 'thr_follow',
        segmentId: 'seg_follow',
        kind: 'message_chunk',
        payload: {'text': '\nMore output while the user reads history.'},
      ));
      await _pumpFollowFrames(tester);
      expect(
        outerPosition().pixels,
        greaterThanOrEqualTo(readingOffset),
        reason: 'Reader must not be pulled toward the bottom on new output.',
      );
      expect(
        tester.getTopLeft(visibleReplyFinder).dy,
        closeTo(visibleTopBefore, 2.0),
        reason: 'Visible reading text must stay visually stationary on new output.',
      );

      await tester.tap(find.byKey(const Key('scroll_to_bottom_btn')));
      await _pumpFollowFrames(tester);
      expect(outerPosition().pixels, lessThanOrEqualTo(1.0));
    });

    testWidgets('single final chunk stays followed at production frame cadence',
        (tester) async {
      final fixture = await _createFollowFixture(tester, completedTurns: 8);
      addTearDown(() {
        fixture.controller.dispose();
        fixture.prompt.dispose();
      });
      ScrollPosition outerPosition() => tester
          .widget<ListView>(find.byType(ListView).first)
          .controller!
          .position;

      fixture.client.pushEvent(EventRecord(
        seq: fixture.nextSeq,
        ts: 1700000500000,
        threadId: 'thr_follow',
        segmentId: 'seg_follow',
        kind: 'message_chunk',
        payload: {
          'text': List.generate(120, (i) => 'Final chunk line $i').join('\n')
        },
      ));
      for (var i = 0; i < 25; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(outerPosition().pixels, lessThanOrEqualTo(1.0));
      expect(find.byKey(const Key('scroll_to_bottom_btn')), findsNothing);

      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      for (var i = 0; i < 25; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(
        outerPosition().pixels,
        lessThanOrEqualTo(1.0),
        reason:
            'Extent-only growth must remain anchored at latest even without a new timeline seq.',
      );
      expect(find.byKey(const Key('scroll_to_bottom_btn')), findsNothing);
    });

    testWidgets(
        'explicit jump corrects growth during its animation with follow disabled',
        (tester) async {
      final fixture =
          await _createFollowFixture(tester, followStreamingOutput: false);
      addTearDown(() {
        fixture.controller.dispose();
        fixture.prompt.dispose();
      });
      ScrollPosition outerPosition() => tester
          .widget<ListView>(find.byType(ListView).first)
          .controller!
          .position;

      fixture.client.pushEvent(EventRecord(
        seq: fixture.nextSeq,
        ts: 1700000500000,
        threadId: 'thr_follow',
        segmentId: 'seg_follow',
        kind: 'message_chunk',
        payload: {
          'text':
              List.generate(80, (i) => 'Initial unfollowed line $i').join('\n')
        },
      ));
      await _pumpFollowFrames(tester);
      expect(find.byKey(const Key('scroll_to_bottom_btn')), findsOneWidget);

      await tester.tap(find.byKey(const Key('scroll_to_bottom_btn')));
      await tester.pump(const Duration(milliseconds: 100));
      fixture.client.pushEvent(EventRecord(
        seq: fixture.nextSeq + 1,
        ts: 1700000501000,
        threadId: 'thr_follow',
        segmentId: 'seg_follow',
        kind: 'message_chunk',
        payload: {
          'text': List.generate(80, (i) => 'Growth during jump $i').join('\n')
        },
      ));
      for (var i = 0; i < 25; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(outerPosition().pixels, lessThanOrEqualTo(1.0));
      expect(find.byKey(const Key('scroll_to_bottom_btn')), findsNothing);
    });

    testWidgets('a slow drag pauses queued follow before the 80px threshold',
        (tester) async {
      final fixture = await _createFollowFixture(tester, completedTurns: 8);
      addTearDown(() {
        fixture.controller.dispose();
        fixture.prompt.dispose();
      });
      ScrollPosition outerPosition() => tester
          .widget<ListView>(find.byType(ListView).first)
          .controller!
          .position;
      final listFinder = find.byType(ListView).first;
      final gesture = await tester.startGesture(
        tester.getTopLeft(listFinder) + const Offset(8, 40),
      );
      var gestureActive = true;
      addTearDown(() async {
        if (gestureActive) await gesture.up();
      });
      await tester.pump();
      await gesture.moveBy(const Offset(0, 40));
      await gesture.moveBy(const Offset(0, 20));
      await tester.pump(const Duration(milliseconds: 50));
      final readingOffset = outerPosition().pixels;
      expect(readingOffset, greaterThan(0));

      fixture.client.pushEvent(EventRecord(
        seq: fixture.nextSeq,
        ts: 1700000500000,
        threadId: 'thr_follow',
        segmentId: 'seg_follow',
        kind: 'message_chunk',
        payload: {
          'text': List.generate(30, (i) => 'Output during drag $i').join('\n')
        },
      ));
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(outerPosition().pixels, greaterThanOrEqualTo(readingOffset - 1.0));
      await gesture.up();
      gestureActive = false;
      await _pumpFollowFrames(tester);
    });

    testWidgets(
        'disabled streaming follow still opens at latest and exposes the jump orb on growth',
        (tester) async {
      final fixture =
          await _createFollowFixture(tester, followStreamingOutput: false);
      addTearDown(() {
        fixture.controller.dispose();
        fixture.prompt.dispose();
      });

      ScrollPosition outerPosition() => tester
          .widget<ListView>(find.byType(ListView).first)
          .controller!
          .position;
      expect(outerPosition().pixels, lessThanOrEqualTo(1.0));

      fixture.client.pushEvent(EventRecord(
        seq: fixture.nextSeq,
        ts: 1700000500000,
        threadId: 'thr_follow',
        segmentId: 'seg_follow',
        kind: 'message_chunk',
        payload: {
          'text': List.generate(100, (i) => 'Unfollowed line $i').join('\n')
        },
      ));
      await _pumpFollowFrames(tester);
      expect(outerPosition().pixels, greaterThan(80));
      expect(find.byKey(const Key('scroll_to_bottom_btn')), findsOneWidget);

      await tester.tap(find.byKey(const Key('scroll_to_bottom_btn')));
      await _pumpFollowFrames(tester);
      expect(outerPosition().pixels, lessThanOrEqualTo(1.0));

      fixture.client.pushEvent(EventRecord(
        seq: fixture.nextSeq + 1,
        ts: 1700000501000,
        threadId: 'thr_follow',
        segmentId: 'seg_follow',
        kind: 'message_chunk',
        payload: {
          'text':
              List.generate(40, (i) => 'Unfollowed after jump $i').join('\n')
        },
      ));
      await _pumpFollowFrames(tester);
      expect(outerPosition().pixels, greaterThan(80));
      expect(find.byKey(const Key('scroll_to_bottom_btn')), findsOneWidget);
    });

    testWidgets(
      'running turn expands live -> auto-collapses on turn_completed leaving final reply + compact diff summary',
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
                  payload: {
                    'text': 'Analyzing parser bottlenecks line by line.'
                  },
                ),
                EventRecord(
                  seq: 3,
                  ts: base + 1500,
                  threadId: 'thr_live',
                  segmentId: 'seg1',
                  kind: 'tool_call',
                  payload: {
                    'toolCallId': 'r1',
                    'kind': 'read',
                    'title': 'Read parser.dart',
                    'status': 'completed'
                  },
                ),
                EventRecord(
                  seq: 4,
                  ts: base + 2000,
                  threadId: 'thr_live',
                  segmentId: 'seg1',
                  kind: 'tool_call',
                  payload: {
                    'toolCallId': 'r2',
                    'kind': 'read',
                    'title': 'Read lexer.dart',
                    'status': 'completed'
                  },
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
                      {
                        'path': 'parser.dart',
                        'oldText': 'var x = 1;',
                        'newText': 'const x = 1;'
                      },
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
        expect(await controller.connectSavedHost(controller.savedHosts.single),
            isTrue);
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

        // While running: reasoning and the unified read+edit activity group are visible; inline diffs stay compact.
        expect(find.byKey(const Key('turn_bar_toggle_turn_u_usr_1')),
            findsOneWidget);
        expect(
            find.byKey(const Key('reasoning_toggle_asst_2')), findsOneWidget);
        expect(find.byKey(const Key('tool_group_run_r1@3')), findsOneWidget);
        expect(find.text('2 files · 1 edit'), findsOneWidget);
        expect(find.byKey(const Key('tool_row_e1')), findsNothing);
        expect(
            find.byKey(const Key('open_full_diff_parser.dart')), findsNothing);
        // Zero Card wrappers around assistant turns or tool rows
        expect(find.byType(Card), findsNothing);

        // Emit final assistant prose and complete turn -> auto-collapses intermediate reasoning & activity group!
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

        // Intermediate reasoning & activity group are now hidden inside the collapsed turn bar
        expect(find.byKey(const Key('reasoning_toggle_asst_2')), findsNothing);
        expect(find.byKey(const Key('tool_group_run_r1@3')), findsNothing);
        // Final prose + single compact file-edit summary + Worked 6s header + copy button stay visible.
        expect(find.textContaining('Worked 6s'), findsOneWidget);
        expect(
            find.textContaining('Replaced mutable variable with const.',
                findRichText: true),
            findsOneWidget);
        expect(find.byKey(const Key('tool_row_e1')), findsOneWidget);
        expect(
            find.byKey(const Key('open_full_diff_parser.dart')), findsNothing);
        expect(find.byKey(const Key('copy_reply_asst_6')), findsOneWidget);

        // The diff remains one tap away, and manual collapse wins over the global default.
        await tester.tap(find.byKey(const Key('tool_row_e1')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('open_full_diff_parser.dart')),
            findsOneWidget);
        await tester.tap(find.byKey(const Key('tool_row_e1')));
        await tester.pumpAndSettle();
        expect(
            find.byKey(const Key('open_full_diff_parser.dart')), findsNothing);

        // Tapping turn bar expands full chronological replay again
        await tester.tap(find.byKey(const Key('turn_bar_toggle_turn_u_usr_1')));
        await tester.pumpAndSettle();
        expect(
            find.byKey(const Key('reasoning_toggle_asst_2')), findsOneWidget);
        expect(find.byKey(const Key('tool_group_run_r1@3')), findsOneWidget);

        // Expanding the merged group reveals individual read + edit tool rows
        await tester.tap(find.byKey(const Key('tool_group_run_r1@3')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('tool_row_r1')), findsOneWidget);
        expect(find.byKey(const Key('tool_row_r2')), findsOneWidget);
        expect(find.byKey(const Key('tool_row_e1')), findsOneWidget);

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

    testWidgets('explicit live re-expand survives turn completion',
        (tester) async {
      final fixture = await _createFollowFixture(tester, completedTurns: 4);
      addTearDown(() {
        fixture.controller.dispose();
        fixture.prompt.dispose();
      });
      fixture.client
        ..pushEvent(EventRecord(
          seq: fixture.nextSeq,
          ts: 1700000500000,
          threadId: 'thr_follow',
          segmentId: 'seg_follow',
          kind: 'thought_chunk',
          payload: {'text': 'Keep this reasoning visible after completion.'},
        ))
        ..pushEvent(EventRecord(
          seq: fixture.nextSeq + 1,
          ts: 1700000500100,
          threadId: 'thr_follow',
          segmentId: 'seg_follow',
          kind: 'tool_call',
          payload: {
            'toolCallId': 'r_live',
            'kind': 'read',
            'title': 'Read live.dart',
            'status': 'completed'
          },
        ));
      await _pumpFollowFrames(tester);
      final toggle = find.byKey(const Key('turn_bar_toggle_turn_u_usr_13'));
      expect(toggle, findsOneWidget);
      await tester.tap(toggle);
      await _pumpFollowFrames(tester);
      expect(find.byKey(const Key('reasoning_toggle_asst_14')), findsNothing);
      await tester.tap(toggle);
      await _pumpFollowFrames(tester);
      expect(find.byKey(const Key('reasoning_toggle_asst_14')), findsOneWidget);

      fixture.client
        ..pushEvent(EventRecord(
          seq: fixture.nextSeq + 2,
          ts: 1700000501000,
          threadId: 'thr_follow',
          segmentId: 'seg_follow',
          kind: 'message_chunk',
          payload: {'text': 'Final response.'},
        ))
        ..pushEvent(EventRecord(
          seq: fixture.nextSeq + 3,
          ts: 1700000502000,
          threadId: 'thr_follow',
          segmentId: 'seg_follow',
          kind: 'turn_completed',
          payload: {'stopReason': 'end_turn'},
        ));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('reasoning_toggle_asst_14')), findsOneWidget);
      expect(find.byKey(const Key('tool_row_r_live')), findsOneWidget);
    });

    testWidgets(
        'quick action matches and dismisses search-revealed turn expansion',
        (tester) async {
      final fixture = await _createFollowFixture(tester, completedTurns: 4);
      addTearDown(() {
        fixture.controller.dispose();
        fixture.prompt.dispose();
      });
      fixture.client
        ..pushEvent(EventRecord(
          seq: fixture.nextSeq,
          ts: 1700000500000,
          threadId: 'thr_follow',
          segmentId: 'seg_follow',
          kind: 'thought_chunk',
          payload: {'text': 'HiddenQuickActionNeedle'},
        ))
        ..pushEvent(EventRecord(
          seq: fixture.nextSeq + 1,
          ts: 1700000500100,
          threadId: 'thr_follow',
          segmentId: 'seg_follow',
          kind: 'tool_call',
          payload: {
            'toolCallId': 'r_quick',
            'kind': 'read',
            'title': 'Read quick.dart',
            'status': 'completed'
          },
        ))
        ..pushEvent(EventRecord(
          seq: fixture.nextSeq + 2,
          ts: 1700000501000,
          threadId: 'thr_follow',
          segmentId: 'seg_follow',
          kind: 'message_chunk',
          payload: {'text': 'Final response.'},
        ))
        ..pushEvent(EventRecord(
          seq: fixture.nextSeq + 3,
          ts: 1700000502000,
          threadId: 'thr_follow',
          segmentId: 'seg_follow',
          kind: 'turn_completed',
          payload: {'stopReason': 'end_turn'},
        ));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('tool_row_r_quick')), findsNothing);

      await tester.drag(find.byType(ListView).first, const Offset(0, 300));
      await _pumpFollowFrames(tester, 20);
      expect(find.byKey(const Key('scroll_to_bottom_btn')), findsOneWidget);
      await tester.tap(find.byKey(const Key('toggle_search_btn')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('conv_search_field')),
          'HiddenQuickActionNeedle');
      await tester.pumpAndSettle();
      expect(find.text('1/1'), findsOneWidget);
      await tester.tap(find.byKey(const Key('scroll_to_bottom_btn')));
      await _pumpFollowFrames(tester);
      expect(find.byKey(const Key('tool_row_r_quick')), findsOneWidget);
      await tester.drag(find.byType(ListView).first, const Offset(0, 200));
      await _pumpFollowFrames(tester, 20);
      expect(find.byKey(const Key('scroll_to_bottom_btn')), findsOneWidget);

      await tester.longPress(find.byKey(const Key('scroll_to_bottom_btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('turn_quick_actions_sheet')), findsOneWidget);
      expect(find.text('Collapse turn work'), findsOneWidget);
      await tester.tap(find.byKey(const Key('quick_action_toggle_turn_work')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('tool_row_r_quick')), findsNothing);
      expect(find.byKey(const Key('reasoning_toggle_asst_14')), findsNothing);
    });

    testWidgets(
        'failed tool auto-expands locations and error turn stays expanded on completion',
        (tester) async {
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
      expect(await controller.connectSavedHost(controller.savedHosts.single),
          isTrue);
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
      'Audit review regressions (P1-1..P1-4, P2-1..P2-6): manual live collapse, dual-pane turn_u_usr_2 isolation, search reveal of group & reasoning, error duration, denied l10n, attachment anchor, and cross-segment toolCallId isolation',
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
        expect(const KiteonStrings(true).localizeToolStatus('DENIED'),
            equals('已拒绝'));
        expect(const KiteonStrings(false).localizeToolStatus('rejected'),
            equals('Denied'));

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
              EventRecord(
                  seq: 1,
                  ts: base,
                  threadId: 'thr_a',
                  segmentId: 'seg_a',
                  kind: 'segment_started',
                  payload: {'engineId': 'agy'}),
              EventRecord(
                seq: 2,
                ts: base + 100,
                threadId: 'thr_a',
                segmentId: 'seg_a',
                kind: 'user_message',
                payload: {
                  'text': '',
                  'attachments': [
                    {
                      'mimeType': 'image/png',
                      'fileName': 'shot.png',
                      'sizeBytes': 2048
                    },
                  ],
                },
              ),
              EventRecord(
                  seq: 3,
                  ts: base + 500,
                  threadId: 'thr_a',
                  segmentId: 'seg_a',
                  kind: 'thought_chunk',
                  payload: {'text': 'SecretNeedle inside reasoning'}),
              EventRecord(
                  seq: 4,
                  ts: base + 1000,
                  threadId: 'thr_a',
                  segmentId: 'seg_a',
                  kind: 'tool_call',
                  payload: {
                    'toolCallId': 'sh1',
                    'kind': 'execute',
                    'title': 'Run dart analyze',
                    'status': 'completed'
                  }),
              EventRecord(
                  seq: 5,
                  ts: base + 1500,
                  threadId: 'thr_a',
                  segmentId: 'seg_a',
                  kind: 'tool_call',
                  payload: {
                    'toolCallId': 'sh2',
                    'kind': 'execute',
                    'title': 'Run SpecialTermCmd',
                    'status': 'completed'
                  }),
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
              EventRecord(
                  seq: 1,
                  ts: base,
                  threadId: 'thr_b',
                  segmentId: 'seg_b1',
                  kind: 'segment_started',
                  payload: {'engineId': 'agy'}),
              EventRecord(
                  seq: 2,
                  ts: base + 100,
                  threadId: 'thr_b',
                  segmentId: 'seg_b1',
                  kind: 'user_message',
                  payload: {'text': 'Run checks'}),
              EventRecord(
                  seq: 3,
                  ts: base + 500,
                  threadId: 'thr_b',
                  segmentId: 'seg_b1',
                  kind: 'tool_call',
                  payload: {
                    'toolCallId': 'dup_id',
                    'kind': 'read',
                    'title': 'Read one.dart',
                    'status': 'completed',
                    'locations': ['one.dart']
                  }),
              EventRecord(
                  seq: 4,
                  ts: base + 1000,
                  threadId: 'thr_b',
                  segmentId: 'seg_b1',
                  kind: 'error',
                  payload: {'message': 'Thread B failure must stay visible'}),
              EventRecord(
                  seq: 5,
                  ts: base + 2000,
                  threadId: 'thr_b',
                  segmentId: 'seg_b2',
                  kind: 'segment_started',
                  payload: {
                    'engineId': 'zcode',
                    'previousEngineId': 'agy',
                    'handoff': true
                  }),
              EventRecord(
                  seq: 6,
                  ts: base + 2100,
                  threadId: 'thr_b',
                  segmentId: 'seg_b2',
                  kind: 'user_message',
                  payload: {'text': 'Continue'}),
              EventRecord(
                  seq: 7,
                  ts: base + 2500,
                  threadId: 'thr_b',
                  segmentId: 'seg_b2',
                  kind: 'tool_call',
                  payload: {
                    'toolCallId': 'dup_id',
                    'kind': 'read',
                    'title': 'Read two.dart',
                    'status': 'completed',
                    'locations': ['two.dart']
                  }),
              EventRecord(
                  seq: 8,
                  ts: base + 3000,
                  threadId: 'thr_b',
                  segmentId: 'seg_b2',
                  kind: 'turn_completed',
                  payload: {'stopReason': 'end_turn'}),
            ];

            fakeClient.thread = thrA;
            fakeClient.multiThreads['thr_a'] =
                (thread: thrA, events: evsA, perms: const []);
            fakeClient.multiThreads['thr_b'] =
                (thread: thrB, events: evsB, perms: const []);
            return fakeClient;
          },
        );
        final promptCtrl = TextEditingController();
        addTearDown(() {
          controller.dispose();
          promptCtrl.dispose();
        });

        await controller.initialize();
        expect(await controller.connectSavedHost(controller.savedHosts.single),
            isTrue);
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
        expect(find.text('Ran 2 commands'), findsOneWidget);

        // Manually collapse the running turn -> stays collapsed even after completion (even with no final prose!)
        await tester.tap(find.byKey(const Key('turn_bar_toggle_turn_u_usr_2')));
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.byKey(const Key('tool_group_run_sh1@4')), findsNothing);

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
        expect(find.byKey(const Key('tool_group_run_sh1@4')), findsNothing);

        // P1-2 + P1-3: Searching for 'SpecialTermCmd' inside the collapsed turn + collapsed Terminal group reveals it!
        await tester.tap(find.byKey(const Key('toggle_search_btn')));
        await tester.pumpAndSettle();
        await tester.enterText(
            find.byKey(const Key('conv_search_field')), 'SpecialTermCmd');
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('tool_row_sh2')), findsOneWidget);

        // Searching for 'SecretNeedle' inside reasoning reveals reasoning_body_asst_3 directly!
        await tester.enterText(
            find.byKey(const Key('conv_search_field')), 'SecretNeedle');
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('reasoning_body_asst_3')), findsOneWidget);

        // Closing search restores user's collapsed preference cleanly
        await tester.tap(find.byKey(const Key('conv_search_close_btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('reasoning_body_asst_3')), findsNothing);
        expect(find.byKey(const Key('tool_group_run_sh1@4')), findsNothing);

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

    test(
        'cross-category tool merging collapses alternating web/file/search/shell/todo calls while isolating subagents',
        () {
      final zh = const KiteonStrings(true);
      final en = const KiteonStrings(false);
      final entries = [
        const TimelineEntry(
            id: 'u1',
            seq: 1,
            kind: TimelineEntryKind.userMessage,
            text: 'Research and audit',
            ts: 1000),
        const TimelineEntry(
          id: 'ag1',
          seq: 2,
          kind: TimelineEntryKind.toolCall,
          toolName: 'Agent',
          toolKind: 'subagent',
          title: 'Explore: Audit timeline',
          status: 'completed',
          subagent: SubagentInfo(
              id: 'sub1',
              agentType: 'Explore',
              description: 'Audit timeline',
              stepCount: 3),
        ),
        const TimelineEntry(
          id: 'ag2',
          seq: 3,
          kind: TimelineEntryKind.toolCall,
          toolName: 'Agent',
          toolKind: 'subagent',
          title: 'Plan: Grouping rules',
          status: 'in_progress',
          subagent: SubagentInfo(
              id: 'sub2',
              agentType: 'Plan',
              description: 'Grouping rules',
              currentActivity: 'Read model.dart'),
        ),
        const TimelineEntry(
            id: 'sh1',
            seq: 4,
            kind: TimelineEntryKind.toolCall,
            toolKind: 'execute',
            title: 'Shell: Bash',
            status: 'completed'),
        const TimelineEntry(
            id: 'wf1',
            seq: 5,
            kind: TimelineEntryKind.toolCall,
            toolKind: 'fetch',
            title: 'Fetch WebFetch',
            status: 'completed'),
        const TimelineEntry(
            id: 'rd1',
            seq: 6,
            kind: TimelineEntryKind.toolCall,
            toolKind: 'read',
            title: 'Read app.dart',
            status: 'completed'),
        const TimelineEntry(
            id: 'gr1',
            seq: 7,
            kind: TimelineEntryKind.toolCall,
            toolKind: 'search',
            title: 'Search: subagent',
            status: 'completed'),
        const TimelineEntry(
            id: 'wf2',
            seq: 8,
            kind: TimelineEntryKind.toolCall,
            toolKind: 'fetch',
            title: 'Fetch https://example.com',
            status: 'completed'),
        const TimelineEntry(
            id: 'td1',
            seq: 9,
            kind: TimelineEntryKind.toolCall,
            toolName: 'TodoWrite',
            toolKind: 'edit',
            title: 'Edit TodoWrite',
            status: 'completed'),
        const TimelineEntry(
            id: 'sh2',
            seq: 10,
            kind: TimelineEntryKind.toolCall,
            toolKind: 'execute',
            title: 'Run flutter test',
            status: 'completed'),
      ];

      final items =
          buildConversationDisplayItems(entries, threadIsRunning: true);
      final turn = items[1] as TurnWorkDisplayItem;
      final units = buildTurnWorkUnits(turn.entries);

      // 2 standalone subagents + 1 single cross-category activity group for all 7 alternating tools!
      expect(units.length, equals(3));
      expect(units[0], isA<EntryWorkUnit>());
      expect(units[1], isA<EntryWorkUnit>());
      expect(units[2], isA<ToolGroupWorkUnit>());

      final group = units[2] as ToolGroupWorkUnit;
      expect(group.kind, equals(ToolGroupKind.activity));
      expect(group.items.length, equals(7));
      expect(
        formatToolGroupSummary(group.bucketCounts, zh),
        equals('查阅 2 网页 · 1 文件 · 搜索 1 次 · 运行 2 命令 · 更新待办'),
      );
      expect(
        formatToolGroupSummary(group.bucketCounts, en),
        equals('2 pages · 1 file · 1 search · 2 cmds · tasks'),
      );

      // Clean placeholder titles
      expect(formatCleanToolTitle(entries[3], zh), equals('运行命令'));
      expect(formatCleanToolTitle(entries[4], zh), equals('抓取网页'));
      expect(formatCleanToolTitle(entries[8], zh), equals('更新任务列表'));
    });

    testWidgets(
      'renders inline SubagentRow with live activity, expandable drawer, SubagentDetailSheet, expandable tool IO, and preserves group expansion while streaming',
      (tester) async {
        final kv = InMemoryKeyValueStore();
        final hostStore = HostStore(kv);
        await hostStore.saveHost(
          const HostProfile(
            daemonId: 'd_sub',
            daemonIdentityPub: 'sub_pub_key_12345678901234567890123456789012',
            daemonName: 'Sub Host',
            url: 'ws://127.0.0.1:8765/ws',
            addedAt: 1,
          ),
        );

        late _TurnFlowFakeClient fakeClient;
        const base = 1700000500000;
        final controller = SessionController(
          hostStore: hostStore,
          clientFactory: (opts) {
            fakeClient = _TurnFlowFakeClient(opts)
              ..thread = const ThreadSummary(
                threadId: 'thr_sub_ui',
                title: 'Subagent stream test',
                cwd: '/ws',
                activeSegmentId: 'seg1',
                activeEngineId: 'zcode',
                status: 'running',
                latestSeq: 4,
                createdAt: base,
                updatedAt: base + 5000,
              )
              ..initialEvents = const [
                EventRecord(
                  seq: 1,
                  ts: base,
                  threadId: 'thr_sub_ui',
                  segmentId: 'seg1',
                  kind: 'user_message',
                  payload: {'text': 'Audit streaming UI'},
                ),
                EventRecord(
                  seq: 2,
                  ts: base + 500,
                  threadId: 'thr_sub_ui',
                  segmentId: 'seg1',
                  kind: 'tool_call',
                  payload: {
                    'toolCallId': 'tc_agent_1',
                    'name': 'Agent',
                    'kind': 'subagent',
                    'title': 'Explore: Inspect mobile timeline',
                    'status': 'in_progress',
                    'subagent': {
                      'id': 'sub_1',
                      'agentType': 'Explore',
                      'description': 'Inspect mobile timeline',
                      'prompt': 'Find where tool rows are grouped.',
                      'status': 'in_progress',
                      'currentActivity': 'Read conversation_turn_model.dart',
                      'stepCount': 2,
                      'steps': [
                        {
                          'id': 'st1',
                          'kind': 'tool',
                          'title': 'Read conversation_turn_model.dart',
                          'toolKind': 'read',
                          'status': 'completed',
                        },
                        {
                          'id': 'st2',
                          'kind': 'message',
                          'text': 'UniqueSubagentFinding in model',
                        },
                      ],
                      'result': 'UniqueSubagentFinding in model',
                    },
                  },
                ),
                EventRecord(
                  seq: 3,
                  ts: base + 1000,
                  threadId: 'thr_sub_ui',
                  segmentId: 'seg1',
                  kind: 'tool_call',
                  payload: {
                    'toolCallId': 'sh_1',
                    'name': 'Bash',
                    'kind': 'execute',
                    'title': 'Shell: Bash',
                    'status': 'completed',
                    'rawInput': {'command': 'git status'},
                    'rawOutput': 'On branch main',
                  },
                ),
                EventRecord(
                  seq: 4,
                  ts: base + 1500,
                  threadId: 'thr_sub_ui',
                  segmentId: 'seg1',
                  kind: 'tool_call',
                  payload: {
                    'toolCallId': 'sh_2',
                    'name': 'Bash',
                    'kind': 'execute',
                    'title': 'Shell: ls',
                    'status': 'completed',
                    'rawInput': {'command': 'ls'},
                    'rawOutput': 'lib test',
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
        await controller.connectSavedHost(controller.savedHosts.single);
        await controller.selectThread('thr_sub_ui');

        await tester.pumpWidget(
          MaterialApp(
            theme: buildKiteonTheme(Brightness.light),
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
        await tester.pump(const Duration(milliseconds: 50));

        Future<void> pumpExpansion() async {
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          await tester.pump(const Duration(milliseconds: 350));
        }

        // 1. Subagent row is visible with role badge, headline, step count, and live preview line!
        expect(
            find.byKey(const Key('subagent_row_tc_agent_1')), findsOneWidget);
        expect(find.text('Explore'), findsOneWidget);
        expect(find.text('Inspect mobile timeline'), findsOneWidget);
        expect(find.text('2 步'), findsOneWidget);
        expect(
            find.byKey(const Key('subagent_live_tc_agent_1')), findsOneWidget);

        // 2. Tap subagent row -> inline drawer expands showing steps & full inspect button
        await tester.tap(find.byKey(const Key('subagent_row_tc_agent_1')));
        await pumpExpansion();
        expect(find.byKey(const Key('subagent_drawer_tc_agent_1')),
            findsOneWidget);
        expect(find.byKey(const Key('subagent_inspect_tc_agent_1')),
            findsOneWidget);

        // 3. Tap inspect full timeline -> opens SubagentDetailSheet cleanly AND updates live while streaming!
        await tester.tap(find.byKey(const Key('subagent_inspect_tc_agent_1')));
        await pumpExpansion();
        expect(find.byKey(const Key('subagent_detail_sheet_tc_agent_1')),
            findsOneWidget);

        // Audit P1-3 regression: push a live subagent step update while SubagentDetailSheet is open -> sheet updates live!
        fakeClient.pushEvent(const EventRecord(
          seq: 5,
          ts: base + 1800,
          threadId: 'thr_sub_ui',
          segmentId: 'seg1',
          kind: 'tool_call_update',
          payload: {
            'toolCallId': 'tc_agent_1',
            'status': 'in_progress',
            'subagent': {
              'id': 'sub_1',
              'status': 'in_progress',
              'stepCount': 3,
              'currentActivity': 'LiveStepInsideOpenSheet',
              'steps': [
                {
                  'id': 'st1',
                  'kind': 'tool',
                  'title': 'Read conversation_turn_model.dart',
                  'toolKind': 'read',
                  'status': 'completed',
                },
                {
                  'id': 'st2',
                  'kind': 'message',
                  'text': 'UniqueSubagentFinding in model',
                },
                {
                  'id': 'st3',
                  'kind': 'tool',
                  'title': 'LiveStepInsideOpenSheet',
                  'toolKind': 'search',
                  'status': 'in_progress',
                },
              ],
            },
          },
        ));
        await pumpExpansion();
        expect(
          find.descendant(
            of: find.byKey(const Key('subagent_detail_sheet_tc_agent_1')),
            matching: find.text('LiveStepInsideOpenSheet'),
          ),
          findsOneWidget,
        );

        Navigator.of(tester.element(
                find.byKey(const Key('subagent_detail_sheet_tc_agent_1'))))
            .pop();
        await pumpExpansion();

        // 4. Expand pure-terminal group (运行 2 个命令), then stream a WebFetch into the same run ->
        //    group merges cross-category AND stays expanded without dropping user state!
        expect(find.text('运行 2 个命令'), findsOneWidget);
        await tester
            .ensureVisible(find.byKey(const Key('tool_group_run_sh_1@3')));
        await tester.pump();
        await tester.tap(find.byKey(const Key('tool_group_run_sh_1@3')));
        await pumpExpansion();
        expect(find.byKey(const Key('tool_row_sh_1')), findsOneWidget);

        // Tap ordinary Bash tool row -> expands rawInput + rawOutput!
        await tester.ensureVisible(find.byKey(const Key('tool_row_sh_1')));
        await tester.pump();
        await tester.tap(find.byKey(const Key('tool_row_sh_1')));
        await pumpExpansion();
        expect(find.byKey(const Key('tool_output_sh_1')), findsOneWidget);
        expect(find.textContaining('On branch main', findRichText: true),
            findsOneWidget);

        fakeClient.pushEvent(const EventRecord(
          seq: 6,
          ts: base + 2000,
          threadId: 'thr_sub_ui',
          segmentId: 'seg1',
          kind: 'tool_call',
          payload: {
            'toolCallId': 'wf_1',
            'name': 'WebFetch',
            'kind': 'fetch',
            'title': 'Fetch WebFetch',
            'status': 'completed',
            'rawInput': {'url': 'https://docs.example.com/guide'},
          },
        ));
        await pumpExpansion();

        // Merged into ONE row with cross-category summary AND remains expanded!
        expect(find.text('查阅 1 网页 · 运行 2 命令'), findsOneWidget);
        await tester.ensureVisible(find.byKey(const Key('tool_row_wf_1')));
        await tester.pump();
        expect(find.byKey(const Key('tool_row_wf_1')), findsOneWidget);
        expect(find.text('抓取网页 · docs.example.com/guide'), findsOneWidget);

        // 4b. Collapse subagent drawer, search for text inside subagent steps -> auto-reveals drawer,
        //     and Audit P2-7 regression: tapping header while search is active collapses it cleanly!
        await tester
            .ensureVisible(find.byKey(const Key('subagent_row_tc_agent_1')));
        await tester.pump();
        await tester.tap(find.byKey(const Key('subagent_row_tc_agent_1')));
        await pumpExpansion();
        expect(
            find.byKey(const Key('subagent_drawer_tc_agent_1')), findsNothing);

        await tester.tap(find.byKey(const Key('toggle_search_btn')));
        await tester.pump();
        await tester.enterText(find.byKey(const Key('conv_search_field')),
            'UniqueSubagentFinding');
        await pumpExpansion();
        expect(find.byKey(const Key('subagent_drawer_tc_agent_1')),
            findsOneWidget);

        // Manual collapse while search is active dismisses search reveal immediately!
        await tester
            .ensureVisible(find.byKey(const Key('subagent_row_tc_agent_1')));
        await tester.pump();
        await tester.tap(find.byKey(const Key('subagent_row_tc_agent_1')));
        await pumpExpansion();
        expect(
            find.byKey(const Key('subagent_drawer_tc_agent_1')), findsNothing);

        // Audit P2-11 regression: in-session search matches rawInput URLs & commands!
        await tester.enterText(find.byKey(const Key('conv_search_field')),
            'docs.example.com/guide');
        await pumpExpansion();
        expect(find.text('1/1'), findsOneWidget);

        await tester.tap(find.byKey(const Key('conv_search_close_btn')));
        await pumpExpansion();

        // 5. Audit P1-2 regression: extreme narrow 320dp @ 2.0x text scale in dark mode has ZERO overflow!
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
                size: Size(320, 568), textScaler: TextScaler.linear(2.0)),
            child: MaterialApp(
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
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Audit P2-10 & P1-4: SubagentRow preserves activityText when expanded and differentiates finished empty state',
      (tester) async {
        var openA = true;
        var openB = true;
        final entryWithOnlyActivity = const TimelineEntry(
          id: 'sub_act_only',
          seq: 1,
          kind: TimelineEntryKind.toolCall,
          toolKind: 'subagent',
          title: 'Explore: Quick check',
          status: 'completed',
          subagent: SubagentInfo(
            id: 's_act',
            agentType: 'Explore',
            description: 'Quick check',
            status: 'completed',
            currentActivity: 'Scanned 4 files cleanly',
          ),
        );
        final entryFinishedEmpty = const TimelineEntry(
          id: 'sub_fin_empty',
          seq: 2,
          kind: TimelineEntryKind.toolCall,
          toolKind: 'subagent',
          title: 'Plan: Empty finish',
          status: 'completed',
          subagent: SubagentInfo(
            id: 's_empty',
            agentType: 'Plan',
            description: 'Empty finish',
            status: 'completed',
          ),
        );
        final zh = const KiteonStrings(true);
        await tester.pumpWidget(
          MaterialApp(
            theme: buildKiteonTheme(Brightness.light),
            home: Scaffold(
              body: Column(
                children: [
                  SubagentRow(
                    entry: entryWithOnlyActivity,
                    turnRunning: false,
                    strings: zh,
                    codeHighlightEnabled: false,
                    isSearchTarget: false,
                    manualOpen: openA,
                    onToggle: (v) => openA = v,
                  ),
                  SubagentRow(
                    entry: entryFinishedEmpty,
                    turnRunning: false,
                    strings: zh,
                    codeHighlightEnabled: false,
                    isSearchTarget: false,
                    manualOpen: openB,
                    onToggle: (v) => openB = v,
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.text('Scanned 4 files cleanly'), findsOneWidget);
        expect(find.text(zh.subagentNoDetailsFinished), findsOneWidget);
        expect(find.text(zh.subagentNoDetailsYet), findsNothing);
      },
    );

    testWidgets(
      'merges edit & failed tools in expanded stream, honors groupFailedTools=false, and collapses >=2 turn diffs into one expandable change summary with search reveal & narrow-screen safety',
      (tester) async {
        final kv = InMemoryKeyValueStore();
        final hostStore = HostStore(kv);
        await hostStore.saveHost(
          const HostProfile(
            daemonId: 'd_edit_merge',
            daemonIdentityPub:
                'edit_merge_key_12345678901234567890123456789012',
            daemonName: 'Edit Merge Host',
            url: 'ws://127.0.0.1:8765/ws',
            addedAt: 1,
          ),
        );

        const base = 1700000600000;
        final events = const <EventRecord>[
          // Turn 1: Completed turn editing 2 files (3 edits total: a.dart x2, b.dart x1)
          EventRecord(
            seq: 1,
            ts: base,
            threadId: 'thr_edit_merge',
            segmentId: 'seg1',
            kind: 'user_message',
            payload: {'text': 'Refactor a.dart and b.dart'},
          ),
          EventRecord(
            seq: 2,
            ts: base + 200,
            threadId: 'thr_edit_merge',
            segmentId: 'seg1',
            kind: 'tool_call',
            payload: {
              'toolCallId': 'ed_a1',
              'kind': 'edit',
              'title': 'Edit lib/a.dart',
              'status': 'completed',
              'diffs': [
                {
                  'path': 'lib/a.dart',
                  'oldText': 'final a = 1;',
                  'newText': 'const a = 1;'
                }
              ],
            },
          ),
          EventRecord(
            seq: 3,
            ts: base + 400,
            threadId: 'thr_edit_merge',
            segmentId: 'seg1',
            kind: 'tool_call',
            payload: {
              'toolCallId': 'ed_a2',
              'kind': 'edit',
              'title': 'Edit lib/a.dart',
              'status': 'completed',
              'diffs': [
                {
                  'path': 'lib/a.dart',
                  'oldText': 'final b = 2;',
                  'newText': 'const b = 2;\nconst UniqueDiffNeedle = 42;'
                }
              ],
            },
          ),
          EventRecord(
            seq: 4,
            ts: base + 600,
            threadId: 'thr_edit_merge',
            segmentId: 'seg1',
            kind: 'tool_call',
            payload: {
              'toolCallId': 'ed_b1',
              'kind': 'edit',
              'title': 'Edit lib/b.dart',
              'status': 'completed',
              'diffs': [
                {
                  'path': 'lib/b.dart',
                  'oldText': 'old();',
                  'newText': 'improved();'
                }
              ],
            },
          ),
          EventRecord(
            seq: 5,
            ts: base + 1000,
            threadId: 'thr_edit_merge',
            segmentId: 'seg1',
            kind: 'message_chunk',
            payload: {'text': 'Refactored both files cleanly.'},
          ),
          EventRecord(
            seq: 6,
            ts: base + 1200,
            threadId: 'thr_edit_merge',
            segmentId: 'seg1',
            kind: 'turn_completed',
            payload: {'stopReason': 'end_turn'},
          ),
          // Turn 2: Completed turn editing ONLY 1 file twice (single-file summary -> 1-tap diff!)
          EventRecord(
            seq: 7,
            ts: base + 2000,
            threadId: 'thr_edit_merge',
            segmentId: 'seg1',
            kind: 'user_message',
            payload: {'text': 'Polish c.dart twice'},
          ),
          EventRecord(
            seq: 8,
            ts: base + 2200,
            threadId: 'thr_edit_merge',
            segmentId: 'seg1',
            kind: 'tool_call',
            payload: {
              'toolCallId': 'ed_c1',
              'kind': 'edit',
              'title': 'Edit lib/c.dart',
              'status': 'completed',
              'diffs': [
                {
                  'path': 'lib/c.dart',
                  'oldText': 'var c1 = 1;',
                  'newText': 'const c1 = 1;'
                }
              ],
            },
          ),
          EventRecord(
            seq: 9,
            ts: base + 2400,
            threadId: 'thr_edit_merge',
            segmentId: 'seg1',
            kind: 'tool_call',
            payload: {
              'toolCallId': 'ed_c2',
              'kind': 'edit',
              'title': 'Edit lib/c.dart',
              'status': 'completed',
              'diffs': [
                {
                  'path': 'lib/c.dart',
                  'oldText': 'var c2 = 2;',
                  'newText': 'const c2 = 2;'
                }
              ],
            },
          ),
          EventRecord(
            seq: 10,
            ts: base + 2600,
            threadId: 'thr_edit_merge',
            segmentId: 'seg1',
            kind: 'message_chunk',
            payload: {'text': 'Polished c.dart.'},
          ),
          EventRecord(
            seq: 11,
            ts: base + 2800,
            threadId: 'thr_edit_merge',
            segmentId: 'seg1',
            kind: 'turn_completed',
            payload: {'stopReason': 'end_turn'},
          ),
          // Turn 3: Running turn with Subagent + Read + Edit + Failed Bash + Edit
          EventRecord(
            seq: 12,
            ts: base + 4000,
            threadId: 'thr_edit_merge',
            segmentId: 'seg1',
            kind: 'user_message',
            payload: {'text': 'Run mixed edits with a failure'},
          ),
          EventRecord(
            seq: 13,
            ts: base + 4100,
            threadId: 'thr_edit_merge',
            segmentId: 'seg1',
            kind: 'tool_call',
            payload: {
              'toolCallId': 'sub_keep',
              'name': 'Agent',
              'kind': 'subagent',
              'title': 'Explore: Check references',
              'status': 'completed',
              'subagent': {
                'id': 's_keep',
                'agentType': 'Explore',
                'description': 'Check references',
                'status': 'completed',
              },
            },
          ),
          EventRecord(
            seq: 14,
            ts: base + 4200,
            threadId: 'thr_edit_merge',
            segmentId: 'seg1',
            kind: 'tool_call',
            payload: {
              'toolCallId': 'rd_mix',
              'kind': 'read',
              'title': 'Read lib/d.dart',
              'status': 'completed',
            },
          ),
          EventRecord(
            seq: 15,
            ts: base + 4300,
            threadId: 'thr_edit_merge',
            segmentId: 'seg1',
            kind: 'tool_call',
            payload: {
              'toolCallId': 'ed_mix1',
              'kind': 'edit',
              'title': 'Edit lib/d.dart',
              'status': 'completed',
              'diffs': [
                {
                  'path': 'lib/d.dart',
                  'oldText': 'x = 1;',
                  'newText': 'x = 2;'
                }
              ],
            },
          ),
          EventRecord(
            seq: 16,
            ts: base + 4400,
            threadId: 'thr_edit_merge',
            segmentId: 'seg1',
            kind: 'tool_call',
            payload: {
              'toolCallId': 'fail_mix',
              'kind': 'execute',
              'title': 'Run flutter test',
              'status': 'failed',
              'rawOutput': 'Test suite exited with code 1',
            },
          ),
          EventRecord(
            seq: 17,
            ts: base + 4500,
            threadId: 'thr_edit_merge',
            segmentId: 'seg1',
            kind: 'tool_call',
            payload: {
              'toolCallId': 'ed_mix2',
              'kind': 'edit',
              'title': 'Edit lib/d.dart',
              'status': 'completed',
              'diffs': [
                {
                  'path': 'lib/d.dart',
                  'oldText': 'x = 2;',
                  'newText': 'x = 3;'
                }
              ],
            },
          ),
        ];

        final controller = SessionController(
          hostStore: hostStore,
          clientFactory: (opts) => _TurnFlowFakeClient(opts)
            ..thread = const ThreadSummary(
              threadId: 'thr_edit_merge',
              title: 'Edit merge test',
              cwd: '/ws',
              activeSegmentId: 'seg1',
              activeEngineId: 'agy',
              status: 'running',
              latestSeq: 17,
              createdAt: base,
              updatedAt: base + 4500,
            )
            ..initialEvents = events,
        );
        final promptCtrl = TextEditingController();
        addTearDown(() {
          controller.dispose();
          promptCtrl.dispose();
        });

        await controller.initialize();
        await controller.connectSavedHost(controller.savedHosts.single);
        await controller.selectThread('thr_edit_merge');

        var groupFailed = true;
        late StateSetter rebuildPane;
        await tester.pumpWidget(
          MaterialApp(
            theme: buildKiteonTheme(Brightness.light),
            home: Scaffold(
              body: StatefulBuilder(
                builder: (_, setLocalState) {
                  rebuildPane = setLocalState;
                  return ListenableBuilder(
                    listenable: controller,
                    builder: (_, __) => ConversationPane(
                      controller: controller,
                      promptController: promptCtrl,
                      strings: const KiteonStrings(true),
                      showBackButton: true,
                      groupConsecutiveTools: true,
                      groupFailedTools: groupFailed,
                    ),
                  );
                },
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));

        Future<void> pumpAnim() async {
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          await tester.pump(const Duration(milliseconds: 350));
        }

        // Turn 3 (running): Subagent stays standalone, while Read + Edit + Failed Bash + Edit merge into 1 row with failure badge!
        expect(find.byKey(const Key('subagent_row_sub_keep')), findsOneWidget);
        expect(find.byKey(const Key('tool_group_run_rd_mix@14')), findsOneWidget);
        expect(find.text('查阅 1 文件 · 编辑 2 处 · 运行 1 命令'), findsOneWidget);
        expect(find.byKey(const Key('tool_group_failed_run_rd_mix@14')),
            findsOneWidget);
        expect(find.text('1 失败'), findsOneWidget);
        expect(find.byKey(const Key('tool_row_fail_mix')), findsNothing);

        // Expanding the merged group auto-expands the failed child inside in smart mode!
        await tester
            .ensureVisible(find.byKey(const Key('tool_group_run_rd_mix@14')));
        await tester.pump();
        await tester.tap(find.byKey(const Key('tool_group_run_rd_mix@14')));
        await pumpAnim();
        expect(find.byKey(const Key('tool_row_fail_mix')), findsOneWidget);
        expect(find.byKey(const Key('tool_output_fail_mix')), findsOneWidget);
        expect(find.byKey(const Key('tool_row_ed_mix1')), findsOneWidget);
        expect(find.byKey(const Key('tool_row_ed_mix2')), findsOneWidget);

        // Turning off groupFailedTools splits fail_mix out standalone while keeping rd_mix+ed_mix1 grouped!
        rebuildPane(() => groupFailed = false);
        await pumpAnim();
        expect(find.byKey(const Key('tool_row_fail_mix')), findsOneWidget);
        expect(find.byKey(const Key('tool_output_fail_mix')), findsOneWidget);
        expect(find.byKey(const Key('tool_group_failed_run_rd_mix@14')),
            findsNothing);
        expect(find.byKey(const Key('tool_row_ed_mix2')), findsOneWidget);
        rebuildPane(() => groupFailed = true);
        await pumpAnim();

        // Turn 2 (collapsed, 1 file edited twice): single summary row -> 1 tap opens merged InlineDiffPreview!
        final singleSummaryKey =
            const Key('turn_diff_summary_turn_u_usr_7::diffs_before');
        await tester.dragUntilVisible(
          find.byKey(singleSummaryKey),
          find.byType(ListView).first,
          const Offset(0, 220),
        );
        await tester.pump();
        expect(find.text('已修改 c.dart（2 处）'), findsOneWidget);
        expect(find.byKey(const Key('open_full_diff_lib/c.dart')), findsNothing);
        await tester.tap(find.byKey(singleSummaryKey));
        await pumpAnim();
        expect(
            find.byKey(const Key('open_full_diff_lib/c.dart')), findsOneWidget);
        expect(find.textContaining('@@ edit #2 @@', findRichText: true),
            findsOneWidget);

        // Turn 1 (collapsed, 2 files / 3 edits): ONE summary row instead of 3 Edit rows!
        final multiSummaryKey =
            const Key('turn_diff_summary_turn_u_usr_1::diffs_before');
        await tester.dragUntilVisible(
          find.byKey(multiSummaryKey),
          find.byType(ListView).first,
          const Offset(0, 220),
        );
        await tester.pump();
        expect(find.text('已修改 2 个文件（3 处）'), findsOneWidget);
        expect(find.byKey(const Key('turn_diff_file_lib/a.dart')), findsNothing);
        expect(find.byKey(const Key('turn_diff_file_lib/b.dart')), findsNothing);

        // Tap multi-file summary -> expands 2 merged per-file rows; tap lib/a.dart -> reveals merged diff!
        await tester.tap(find.byKey(multiSummaryKey));
        await pumpAnim();
        expect(
            find.byKey(const Key('turn_diff_file_lib/a.dart')), findsOneWidget);
        expect(
            find.byKey(const Key('turn_diff_file_lib/b.dart')), findsOneWidget);
        expect(find.text('lib/a.dart · 2 处'), findsOneWidget);
        expect(find.byKey(const Key('open_full_diff_lib/a.dart')), findsNothing);
        await tester.tap(find.byKey(const Key('turn_diff_file_lib/a.dart')));
        await pumpAnim();
        expect(
            find.byKey(const Key('open_full_diff_lib/a.dart')), findsOneWidget);

        // Collapse Turn 1 summary again, then search for UniqueDiffNeedle -> auto-reveals summary + lib/a.dart diff!
        await tester
            .ensureVisible(find.byKey(const Key('turn_diff_file_lib/a.dart')));
        await tester.pump();
        await tester.tap(find.byKey(const Key('turn_diff_file_lib/a.dart')));
        await pumpAnim();
        await tester.ensureVisible(find.byKey(multiSummaryKey));
        await tester.pump();
        await tester.tap(find.byKey(multiSummaryKey));
        await pumpAnim();
        expect(find.byKey(const Key('turn_diff_file_lib/a.dart')), findsNothing);

        await tester.tap(find.byKey(const Key('toggle_search_btn')));
        await tester.pump();
        await tester.enterText(
            find.byKey(const Key('conv_search_field')), 'UniqueDiffNeedle');
        await pumpAnim();
        expect(find.text('1/1'), findsOneWidget);
        expect(
            find.byKey(const Key('turn_diff_file_lib/a.dart')), findsOneWidget);
        expect(
            find.byKey(const Key('open_full_diff_lib/a.dart')), findsOneWidget);

        // Narrow 320dp @ 2.0x text scale safety check -> zero RenderFlex overflow!
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
                size: Size(320, 568), textScaler: TextScaler.linear(2.0)),
            child: MaterialApp(
              theme: buildKiteonTheme(Brightness.dark),
              home: Scaffold(
                body: ListenableBuilder(
                  listenable: controller,
                  builder: (_, __) => ConversationPane(
                    controller: controller,
                    promptController: promptCtrl,
                    strings: const KiteonStrings(true),
                    showBackButton: true,
                    groupConsecutiveTools: true,
                    groupFailedTools: true,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'SettingsPage exposes groupFailedTools toggle (default on) and disables it when tool grouping is off',
      (tester) async {
        final prefs = UiPrefsController(InMemoryBlobStore());
        final appLock = AppLockController(InMemoryKeyValueStore());
        addTearDown(() {
          prefs.dispose();
          appLock.dispose();
        });
        await appLock.load();

        await tester.pumpWidget(
          MaterialApp(
            theme: buildKiteonTheme(Brightness.light),
            home: SettingsPage(prefs: prefs, appLock: appLock),
          ),
        );
        await tester.pumpAndSettle();

        final failedSwitchFinder =
            find.byKey(const Key('settings_group_failed_tools_switch'));
        await tester.scrollUntilVisible(
          failedSwitchFinder,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();

        var failedTile = tester.widget<SwitchListTile>(failedSwitchFinder);
        expect(failedTile.value, isTrue);
        expect(failedTile.onChanged, isNotNull);

        await tester.tap(failedSwitchFinder);
        await tester.pumpAndSettle();
        expect(prefs.groupFailedTools, isFalse);

        final groupSwitchFinder =
            find.byKey(const Key('settings_group_tools_switch'));
        await tester.ensureVisible(groupSwitchFinder);
        await tester.pumpAndSettle();
        await tester.tap(groupSwitchFinder);
        await tester.pumpAndSettle();
        expect(prefs.groupConsecutiveTools, isFalse);

        await tester.ensureVisible(failedSwitchFinder);
        await tester.pumpAndSettle();
        failedTile = tester.widget<SwitchListTile>(failedSwitchFinder);
        expect(failedTile.onChanged, isNull);
      },
    );

    testWidgets(
      'Adversarial review regressions: ./ path parity with DiffViewerPage, 320dp@2.0x expanded InlineDiffPreview zero overflow, collapsed/multi-file GlobalKey anchors, isFileEditTool guards, collapsed groupFailedTools=false, empty diffs & succeeded rawOutput reveal',
      (tester) async {
        // #4: Non-edit toolName (Bash) with edit-like title must NOT be misclassified as fileEdit;
        // MCP/str_replace edit names and spaced/backtick paths ARE classified & extracted.
        expect(
          classifyToolActionBucket(const TimelineEntry(
            id: 'bash_upd',
            seq: 1,
            kind: TimelineEntryKind.toolCall,
            toolName: 'Bash',
            title: 'Update dependencies',
            status: 'completed',
          )),
          equals(ToolActionBucket.terminal),
        );
        expect(
          isFileEditTool(const TimelineEntry(
            id: 'mcp_ed',
            seq: 2,
            kind: TimelineEntryKind.toolCall,
            toolName: 'mcp__fs__write_file',
            title: 'Write config',
            status: 'completed',
          )),
          isTrue,
        );
        expect(
          isFileEditTool(const TimelineEntry(
            id: 'str_rep',
            seq: 3,
            kind: TimelineEntryKind.toolCall,
            toolName: 'str_replace_editor',
            title: 'Replace snippet',
            status: 'completed',
          )),
          isTrue,
        );
        expect(
          extractEditedFilePaths(const TimelineEntry(
            id: 'bt_ed',
            seq: 4,
            kind: TimelineEntryKind.toolCall,
            toolKind: 'edit',
            title: 'Edit `lib/My File.dart`',
            status: 'completed',
          )),
          equals({'lib/My File.dart'}),
        );

        // #1: ./lib/a.dart and lib\a.dart normalize identically in InlineDiffPreview & DiffViewerPage
        String? openedPath;
        const mixedPathDiffs = [
          DiffContent(path: './lib/a.dart', oldText: 'a = 1;', newText: 'a = 2;'),
          DiffContent(path: r'lib\a.dart', oldText: 'b = 1;', newText: 'b = 2;'),
        ];
        await tester.pumpWidget(
          MaterialApp(
            theme: buildKiteonTheme(Brightness.light),
            home: Scaffold(
              body: InlineDiffPreview(
                diffs: mixedPathDiffs,
                strings: const KiteonStrings(false),
                onOpenFullDiff: (p) => openedPath = p,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('open_full_diff_lib/a.dart')), findsOneWidget);
        await tester.tap(find.byKey(const Key('open_full_diff_lib/a.dart')));
        expect(openedPath, equals('lib/a.dart'));

        await tester.pumpWidget(
          MaterialApp(
            theme: buildKiteonTheme(Brightness.light),
            home: DiffViewerPage(
              diffs: mixedPathDiffs,
              initialPath: openedPath,
              strings: const KiteonStrings(false),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('File Changes (1)'), findsOneWidget);
        expect(find.byKey(const Key('diff_file_header_lib/a.dart')), findsOneWidget);
        expect(find.textContaining('@@ edit #2 @@'), findsOneWidget);

        // #2 + #3 + #7 + #8: Multi-file TurnDiffSummaryGroupRow on tight 320dp @ 2.0x text scale,
        // collapsed GlobalKey mounting, fewest-entries-first multi-file anchor, empty-diff note, and rawOutput reveal.
        final keysByIdx = <int, GlobalKey>{};
        GlobalKey resolveKey(TimelineEntry e, int idx) =>
            keysByIdx.putIfAbsent(idx, GlobalKey.new);

        final multiItems = const [
          IndexedTimelineEntry(
            index: 1,
            entry: TimelineEntry(
              id: 'ed1',
              seq: 2,
              kind: TimelineEntryKind.toolCall,
              toolKind: 'edit',
              title: 'Edit lib/a.dart',
              status: 'completed',
              rawOutput: 'Applied hunk cleanly to a.dart',
              diffs: [
                DiffContent(
                  path: 'lib/a.dart',
                  oldText: 'oldLine();',
                  newText: 'newLine();',
                ),
              ],
            ),
          ),
          IndexedTimelineEntry(
            index: 2,
            entry: TimelineEntry(
              id: 'ed2',
              seq: 3,
              kind: TimelineEntryKind.toolCall,
              toolKind: 'edit',
              title: 'Apply patch',
              status: 'completed',
              diffs: [
                DiffContent(
                  path: 'lib/a.dart',
                  oldText: 'x = 1;',
                  newText: 'x = 2;',
                ),
                DiffContent(
                  path: 'lib/b.dart',
                  oldText: 'same();',
                  newText: 'same();',
                ),
              ],
            ),
          ),
        ];

        // Collapsed multi-file summary STILL mounts GlobalKey for active/first entry (#3)
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: Size(320, 568),
              textScaler: TextScaler.linear(2.0),
            ),
            child: MaterialApp(
              theme: buildKiteonTheme(Brightness.light),
              home: Scaffold(
                body: ListView(
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  children: [
                    TurnDiffSummaryGroupRow(
                      summaryStateKey: 'turn_1::diffs_before',
                      items: multiItems,
                      turnRunning: false,
                      strings: const KiteonStrings(true),
                      codeHighlightEnabled: true,
                      matchedEntryIndices: const {},
                      activeSearchEntryIdx: -1,
                      entryKeyResolver: resolveKey,
                      cachedDiffTotals: (_) => (add: 1234, del: 567),
                      manualOpen: false,
                      toolOpenMap: const {},
                      onToggleSummary: (_) {},
                      onToggleTool: (_, __) {},
                      onOpenFullDiff: (_) {},
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(keysByIdx[1]?.currentContext, isNotNull);
        expect(tester.takeException(), isNull);

        // Expanded multi-file summary at 320dp @ 2.0x with BOTH files expanded:
        // - Zero RenderFlex overflow even with +1234/-567 and indented InlineDiffPreview (#2)
        // - ed2 anchors to lib/b.dart and ed1 anchors to lib/a.dart (#3)
        // - lib/b.dart (oldText == newText) shows "无行级变更" instead of blank area (#7)
        // - lib/a.dart displays succeeded rawOutput so search matches are visible (#8)
        keysByIdx.clear();
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: Size(320, 568),
              textScaler: TextScaler.linear(2.0),
            ),
            child: MaterialApp(
              theme: buildKiteonTheme(Brightness.light),
              home: Scaffold(
                body: ListView(
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  children: [
                    TurnDiffSummaryGroupRow(
                      summaryStateKey: 'turn_1::diffs_before',
                      items: multiItems,
                      turnRunning: false,
                      strings: const KiteonStrings(true),
                      codeHighlightEnabled: true,
                      toolDetailsDisplayMode: ToolDetailsDisplayMode.expanded,
                      matchedEntryIndices: const {2},
                      activeSearchEntryIdx: 2,
                      entryKeyResolver: resolveKey,
                      cachedDiffTotals: (_) => (add: 1234, del: 567),
                      manualOpen: true,
                      toolOpenMap: const {},
                      onToggleSummary: (_) {},
                      onToggleTool: (_, __) {},
                      onOpenFullDiff: (_) {},
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(keysByIdx[1]?.currentContext, isNotNull);
        expect(keysByIdx[2]?.currentContext, isNotNull);
        expect(find.text('无行级变更'), findsOneWidget);
        expect(find.textContaining('Applied hunk cleanly to a.dart'),
            findsOneWidget);

        // #6: Collapsed TurnWorkSection with groupFailedTools=false keeps failed diff edit standalone
        // while still collapsing contiguous non-failed diff edits into TurnDiffSummaryGroupRow!
        final collapsedFailTurn = TurnWorkDisplayItem(
          turnKey: 'turn_fail_split',
          isLatestTurn: false,
          isRunning: false,
          entries: const [
            IndexedTimelineEntry(
              index: 0,
              entry: TimelineEntry(
                id: 'ok1',
                seq: 1,
                kind: TimelineEntryKind.toolCall,
                toolKind: 'edit',
                title: 'Edit ok1.dart',
                status: 'completed',
                diffs: [
                  DiffContent(path: 'ok1.dart', oldText: 'a', newText: 'b')
                ],
              ),
            ),
            IndexedTimelineEntry(
              index: 1,
              entry: TimelineEntry(
                id: 'ok2',
                seq: 2,
                kind: TimelineEntryKind.toolCall,
                toolKind: 'edit',
                title: 'Edit ok2.dart',
                status: 'completed',
                diffs: [
                  DiffContent(path: 'ok2.dart', oldText: 'c', newText: 'd')
                ],
              ),
            ),
            IndexedTimelineEntry(
              index: 2,
              entry: TimelineEntry(
                id: 'fail_ed',
                seq: 3,
                kind: TimelineEntryKind.toolCall,
                toolKind: 'edit',
                title: 'Edit broken.dart',
                status: 'failed',
                rawOutput: 'Patch conflict',
                diffs: [
                  DiffContent(path: 'broken.dart', oldText: 'e', newText: 'f')
                ],
              ),
            ),
            IndexedTimelineEntry(
              index: 3,
              entry: TimelineEntry(
                id: 'reply_1',
                seq: 4,
                kind: TimelineEntryKind.assistantTurn,
                text: 'Two files updated; broken.dart had a conflict.',
                stopReason: 'end_turn',
              ),
            ),
          ],
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: buildKiteonTheme(Brightness.light),
            home: Scaffold(
              body: ListView(
                children: [
                  TurnWorkSection(
                    turn: collapsedFailTurn,
                    strings: const KiteonStrings(false),
                    codeHighlightEnabled: true,
                    allDiffs: const [],
                    matchedEntryIndices: const {},
                    activeSearchEntryIdx: -1,
                    activeMatchInThought: false,
                    entryKeyResolver: (_, __) => GlobalKey(),
                    cachedDiffTotals: (_) => (add: 1, del: 1),
                    locationsFilter: (_, __) => const [],
                    manualTurnOpen: false,
                    liveCollapsed: false,
                    toolOpenMap: const {},
                    toolGroupOpenMap: const {},
                    reasoningOpenMap: const {},
                    onToggleTurn: ({required isRunning, required nextExpanded}) {},
                    onTurnCompleted: () {},
                    onToggleTool: (_, __) {},
                    onToggleToolGroup: (_, __) {},
                    onToggleReasoning: (_, __) {},
                    onOpenFullDiff: (_) {},
                    onCopyReply: (_) {},
                    groupConsecutiveTools: true,
                    groupFailedTools: false,
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        // ok1 + ok2 collapsed into one summary row, while fail_ed stays standalone & expanded in smart mode!
        expect(find.text('Edited 2 files'), findsOneWidget);
        expect(find.byKey(const Key('tool_row_fail_ed')), findsOneWidget);
        expect(find.byKey(const Key('tool_output_fail_ed')), findsOneWidget);
      },
    );

    testWidgets(
      'ACP invoke_subagent PascalCase metadata & swarm add render as SubagentRow while failed subagent keeps turn open',
      (tester) async {
        final state = ThreadTimelineState(threadId: 'thr_acp_sub');
        state.applyEvent(const EventRecord(
          seq: 1,
          ts: 1000,
          threadId: 'thr_acp_sub',
          segmentId: 'seg_1',
          kind: 'user_message',
          payload: {'text': 'Check subagents'},
        ));
        state.applyEvent(const EventRecord(
          seq: 2,
          ts: 1100,
          threadId: 'thr_acp_sub',
          segmentId: 'seg_1',
          kind: 'tool_call',
          payload: {
            'toolCallId': 'tc_inv',
            'name': 'invoke_subagent',
            'title': 'invoke_subagent',
            'kind': 'other',
            'status': 'completed',
            'rawInput': {
              'TypeName': 'research',
              'Role': 'Codebase Researcher',
              'Prompt': 'Inspect router paths',
            },
          },
        ));
        state.applyEvent(const EventRecord(
          seq: 3,
          ts: 1200,
          threadId: 'thr_acp_sub',
          segmentId: 'seg_1',
          kind: 'tool_call',
          payload: {
            'toolCallId': 'tc_sw_add',
            'name': 'swarm',
            'kind': 'other',
            'status': 'completed',
            'rawInput': {
              'action': 'add',
              'name': 'auditor',
              'brief': 'Check security invariants',
            },
          },
        ));
        state.applyEvent(const EventRecord(
          seq: 4,
          ts: 1300,
          threadId: 'thr_acp_sub',
          segmentId: 'seg_1',
          kind: 'tool_call',
          payload: {
            'toolCallId': 'tc_sw_status',
            'name': 'swarm',
            'kind': 'other',
            'status': 'completed',
            'rawInput': {'action': 'status'},
          },
        ));
        state.applyEvent(const EventRecord(
          seq: 5,
          ts: 1400,
          threadId: 'thr_acp_sub',
          segmentId: 'seg_1',
          kind: 'tool_call',
          payload: {
            'toolCallId': 'tc_sub_fail',
            'name': 'Agent',
            'kind': 'subagent',
            'status': 'completed',
            'subagent': {
              'agentType': 'Explore',
              'description': 'Failing child',
              'status': 'failed',
            },
          },
        ));
        state.applyEvent(const EventRecord(
          seq: 6,
          ts: 1500,
          threadId: 'thr_acp_sub',
          segmentId: 'seg_1',
          kind: 'message_chunk',
          payload: {'text': 'Finished.'},
        ));

        final invEntry = state.entries[1];
        final swarmAddEntry = state.entries[2];
        final swarmStatusEntry = state.entries[3];
        expect(isSubagentEntry(invEntry), isTrue);
        expect(isSubagentEntry(swarmAddEntry), isTrue);
        expect(isSubagentEntry(swarmStatusEntry), isFalse);

        final s = const KiteonStrings(false);
        final invHeader = formatSubagentHeader(invEntry, s);
        expect(invHeader.badge, equals('research'));
        expect(invHeader.headline, equals('Codebase Researcher'));

        final swarmHeader = formatSubagentHeader(swarmAddEntry, s);
        expect(swarmHeader.badge, equals('auditor'));
        expect(swarmHeader.headline, equals('Check security invariants'));

        final items = buildConversationDisplayItems(state.entries, threadIsRunning: false);
        final turn = items.whereType<TurnWorkDisplayItem>().single;
        expect(turn.hasError, isTrue);
        expect(turn.defaultOpen, isTrue);

        var openInv = true;
        await tester.pumpWidget(
          MaterialApp(
            theme: buildKiteonTheme(Brightness.light),
            home: Scaffold(
              body: SubagentRow(
                entry: invEntry,
                turnRunning: false,
                strings: s,
                codeHighlightEnabled: false,
                isSearchTarget: false,
                manualOpen: openInv,
                onToggle: (v) => openInv = v,
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.text('research'), findsOneWidget);
        expect(find.text('Codebase Researcher'), findsOneWidget);
        expect(find.text('Inspect router paths'), findsOneWidget);
      },
    );
  });
}
