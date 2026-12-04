import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/ui/conversation_pane.dart';
import 'package:kiteon_mobile/ui/markdown_view.dart';

class _StreamingWaitClient extends KiteonClient {
  _StreamingWaitClient(super.options);

  bool _connected = false;
  final StreamController<EventRecord> _ev = StreamController<EventRecord>.broadcast();
  final StreamController<SyncBatch> _sync = StreamController<SyncBatch>.broadcast();
  final StreamController<ThreadSummary> _upd = StreamController<ThreadSummary>.broadcast();
  final StreamController<String> _del = StreamController<String>.broadcast();
  final StreamController<KiteonConnectionState> _st = StreamController<KiteonConnectionState>.broadcast();

  static const ThreadSummary _runningThread = ThreadSummary(
    threadId: 'thr_wait',
    cwd: '/workspace/app',
    title: 'Wait indicator test',
    activeEngineId: 'agy',
    activeSegmentId: 'seg_1',
    status: 'running',
    latestSeq: 2,
    createdAt: 1,
    updatedAt: 2,
  );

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
    return const ServerReadyInfo(daemonId: 'd_wait', daemonName: 'Wait Host', paired: true);
  }

  @override
  Future<List<ThreadSummary>> listThreads() async => const [_runningThread];

  @override
  Future<EngineCatalog> listEngines() async => const EngineCatalog(engines: [], defaultEngineId: '');

  @override
  Future<SyncBatch> subscribeThread(String threadId, {int afterSeq = 0, String? syncEpoch}) async {
    return const SyncBatch(
      threadId: 'thr_wait',
      thread: _runningThread,
      segments: [],
      latestSeq: 2,
      pendingPermissions: [],
      config: SessionConfigSnapshot(),
      events: [
        EventRecord(
          seq: 1,
          ts: 1,
          threadId: 'thr_wait',
          segmentId: 'seg_1',
          kind: 'segment_started',
          payload: {'engineId': 'agy'},
        ),
        EventRecord(
          seq: 2,
          ts: 2,
          threadId: 'thr_wait',
          segmentId: 'seg_1',
          kind: 'user_message',
          payload: {'text': 'Run full audit'},
        ),
      ],
    );
  }

  void emitFirstAssistantChunk() {
    _ev.add(
      const EventRecord(
        seq: 3,
        ts: 3,
        threadId: 'thr_wait',
        segmentId: 'seg_1',
        kind: 'message_chunk',
        payload: {'text': 'Starting analysis...'},
      ),
    );
  }

  void emitToolCallAfterAssistant() {
    _ev.add(
      const EventRecord(
        seq: 4,
        ts: 4,
        threadId: 'thr_wait',
        segmentId: 'seg_1',
        kind: 'tool_call',
        payload: {'toolCallId': 'tc_1', 'title': 'Run lint', 'status': 'completed'},
      ),
    );
  }

  void simulateDisconnect() {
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

void main() {
  testWidgets(
    'Batch D: long fenced code blocks (>24 lines) fold by default, expand/collapse cleanly, copy FULL code while collapsed, and stay unfolded while streaming',
    (tester) async {
      String? copied;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null),
      );

      final longLines = List.generate(35, (i) => 'final line${i + 1} = ${i + 1};');
      final longMarkdown = '```dart\n${longLines.join('\n')}\n```';

      await tester.pumpWidget(
        MaterialApp(
          theme: buildKiteonTheme(Brightness.dark),
          home: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: KiteonMarkdownView(
                data: longMarkdown,
                strings: const KiteonStrings(true),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Default collapsed: line1 visible, line35 hidden, toggle shows '展开全部 35 行'
      expect(find.textContaining('line1 = 1;', findRichText: true), findsOneWidget);
      expect(find.textContaining('line35 = 35;', findRichText: true), findsNothing);
      expect(find.byKey(const ValueKey('code_block_toggle_btn')), findsOneWidget);
      expect(find.text('展开全部 35 行'), findsOneWidget);

      // Copy while collapsed must still copy ALL 35 lines!
      await tester.tap(find.byKey(const ValueKey('code_block_copy_btn')));
      await tester.pumpAndSettle();
      expect(copied, contains('final line35 = 35;'));
      // Dismiss SnackBar so it does not cover the footer toggle button in 600px test viewport
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();

      // Expand -> line35 now visible and label switches to '收起代码'
      await tester.ensureVisible(find.byKey(const ValueKey('code_block_toggle_btn')));
      await tester.tap(find.byKey(const ValueKey('code_block_toggle_btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('line35 = 35;', findRichText: true), findsOneWidget);
      expect(find.text('收起代码'), findsOneWidget);

      // Collapse again -> line35 hidden again
      await tester.ensureVisible(find.byKey(const ValueKey('code_block_toggle_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('code_block_toggle_btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('line35 = 35;', findRichText: true), findsNothing);

      // While streaming: never fold even when > 24 lines
      await tester.pumpWidget(
        MaterialApp(
          theme: buildKiteonTheme(Brightness.dark),
          home: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: KiteonMarkdownView(
                data: longMarkdown,
                strings: const KiteonStrings(false),
                streaming: true,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('code_block_toggle_btn')), findsNothing);
      expect(find.textContaining('line35 = 35;', findRichText: true), findsOneWidget);
    },
  );

  testWidgets(
    'Batch D: pre-first-token working indicator appears while running before first chunk and disappears once streaming begins (360dp @ 1.4x dark mode zero overflow)',
    (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      tester.platformDispatcher.textScaleFactorTestValue = 1.4;
      addTearDown(() {
        tester.platformDispatcher.clearTextScaleFactorTestValue();
        tester.view.reset();
      });

      final kv = InMemoryKeyValueStore();
      final hostStore = HostStore(kv);
      final dpk = toBase64Url(randomBytes(32));
      await hostStore.saveHost(HostProfile(
        daemonId: 'd_wait',
        daemonName: 'Wait Host',
        url: 'ws://127.0.0.1:8765/ws',
        daemonIdentityPub: dpk,
        addedAt: 1,
      ));

      late _StreamingWaitClient fakeClient;
      final controller = SessionController(
        hostStore: hostStore,
        autoReconnectDelays: const [],
        clientFactory: (opts) {
          fakeClient = _StreamingWaitClient(opts);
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
      await controller.selectThread('thr_wait');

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
      await tester.pump(const Duration(milliseconds: 50));

      // Before first assistant chunk arrives -> working indicator is visible
      expect(find.byKey(const Key('agent_working_indicator')), findsOneWidget);
      expect(find.text('正在思考与处理…'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Once first assistant chunk streams -> working indicator disappears cleanly
      fakeClient.emitFirstAssistantChunk();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byKey(const Key('agent_working_indicator')), findsNothing);
      expect(find.textContaining('Starting analysis', findRichText: true), findsOneWidget);

      // Audit P2-3 regression: tool_call appended after an active assistantTurn must NOT re-show working row
      fakeClient.emitToolCallAfterAssistant();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byKey(const Key('agent_working_indicator')), findsNothing);

      // Audit P2-2 regression: disconnecting mid-turn immediately suppresses working row
      fakeClient.simulateDisconnect();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byKey(const Key('agent_working_indicator')), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Batch D audit review regressions: multi-block independent folding, 36dp copy touch target, and dark/light theme disabled/selected states',
    (tester) async {
      // P3-4 & P3-5: verify dark & light theme selection tokens + disabled SegmentedButton styling
      final darkTheme = buildKiteonTheme(Brightness.dark);
      final lightTheme = buildKiteonTheme(Brightness.light);
      expect(darkTheme.colorScheme.secondaryContainer, equals(AppThemeSpec.dark.colors.accent));
      expect(darkTheme.colorScheme.onSecondaryContainer, equals(AppThemeSpec.dark.colors.brandAccentBright));
      expect(lightTheme.colorScheme.onSecondaryContainer, equals(AppThemeSpec.light.colors.brandAccent));
      expect(
        darkTheme.segmentedButtonTheme.style?.foregroundColor?.resolve({WidgetState.disabled}),
        equals(AppThemeSpec.dark.colors.foreground.withValues(alpha: 0.38)),
      );
      expect(darkTheme.chipTheme.labelStyle?.fontSize, isNotNull);

      // P2-1 & P3-6: two independent >24-line code blocks in one reply + >=36dp copy target
      final blockA = List.generate(28, (i) => 'const a${i + 1} = ${i + 1};').join('\n');
      final blockB = List.generate(28, (i) => 'const b${i + 1} = ${i + 1};').join('\n');
      await tester.pumpWidget(
        MaterialApp(
          theme: darkTheme,
          home: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: KiteonMarkdownView(
                data: '```ts\n$blockA\n```\n\n```ts\n$blockB\n```',
                strings: const KiteonStrings(false),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Copy button target must be >= 36x36 dp
      final copySize = tester.getSize(find.byKey(const ValueKey('code_block_copy_btn')).first);
      expect(copySize.width, greaterThanOrEqualTo(36));
      expect(copySize.height, greaterThanOrEqualTo(36));

      // Expanding block 0 leaves block 1 collapsed
      final toggles = find.byKey(const ValueKey('code_block_toggle_btn'));
      expect(toggles, findsNWidgets(2));
      await tester.ensureVisible(toggles.first);
      await tester.pumpAndSettle();
      await tester.tap(toggles.first);
      await tester.pumpAndSettle();
      expect(find.textContaining('a28 = 28;', findRichText: true), findsOneWidget);
      expect(find.textContaining('b28 = 28;', findRichText: true), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
