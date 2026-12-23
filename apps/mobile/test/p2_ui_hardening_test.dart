import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/breakpoints.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/send_queue_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/state/ui_prefs.dart';
import 'package:kiteon_mobile/ui/conversation_pane.dart';
import 'package:kiteon_mobile/ui/conversation_search.dart';
import 'package:kiteon_mobile/ui/conversation_turn_widgets.dart';
import 'package:kiteon_mobile/ui/image_annotator_page.dart';
import 'package:kiteon_mobile/ui/interaction_cards.dart';
import 'package:kiteon_mobile/ui/kiteon_app.dart';
import 'package:kiteon_mobile/ui/markdown_view.dart';
import 'package:kiteon_mobile/ui/pairing_page.dart';
import 'package:kiteon_mobile/ui/slash_command_menu.dart';
import 'package:kiteon_mobile/ui/workspace_tab_dropdown.dart';

// 1x1 transparent PNG
final Uint8List _samplePngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

class _CountingBlobStore extends InMemoryBlobStore {
  int writeCount = 0;

  @override
  Future<void> write(String key, String content) {
    writeCount++;
    return super.write(key, content);
  }
}

class _HardeningFakeClient extends KiteonClient {
  _HardeningFakeClient(
    super.options, {
    required this.threads,
    this.workspaces = const [],
    this.engines = const [],
    this.failCreateThread = false,
    this.failSendPrompt = false,
  });

  final List<ThreadSummary> threads;
  final List<WorkspaceDescriptor> workspaces;
  final List<EngineDescriptor> engines;
  bool failCreateThread;
  bool failSendPrompt;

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

  final Map<String, List<EventRecord>> historyByThread = {};
  final List<({String threadId, String text})> sentPrompts = [];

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
      daemonId: 'd_hardening',
      daemonName: 'Desktop Hub',
      paired: true,
    );
  }

  @override
  Future<List<ThreadSummary>> listThreads() async => List.of(threads);

  @override
  Future<WorkspaceDirectorySnapshot> listWorkspaces() async =>
      WorkspaceDirectorySnapshot(
        supported: true,
        workspaces: List.of(workspaces),
      );

  @override
  Future<EngineCatalog> listEngines() async => EngineCatalog(
        engines: List.of(engines),
        defaultEngineId: engines.isEmpty ? '' : engines.first.id,
      );

  @override
  Future<SyncBatch> subscribeThread(
    String threadId, {
    int afterSeq = 0,
    String? syncEpoch,
  }) async {
    final t = threads.firstWhere((x) => x.threadId == threadId);
    final evs = (historyByThread[threadId] ?? const <EventRecord>[])
        .where((e) => e.seq > afterSeq)
        .toList(growable: false);
    final latest = evs.isEmpty ? afterSeq : evs.last.seq;
    return SyncBatch(
      threadId: threadId,
      thread: t,
      segments: const [],
      events: evs,
      fullReset: afterSeq == 0,
      latestSeq: latest,
      pendingPermissions: const [],
      config: const SessionConfigSnapshot(),
    );
  }

  @override
  Future<void> unsubscribeThread(String threadId) async {}

  @override
  Future<ThreadSummary> createThread({
    required String cwd,
    String? engineId,
    String? modelId,
    String? title,
    String? workspaceId,
  }) async {
    if (failCreateThread) {
      throw KiteonClientException('Host path not found', code: 'RPC_ERR');
    }
    final created = ThreadSummary(
      threadId: 'thr_created_${threads.length + 1}',
      title: title ?? 'New Thread',
      cwd: cwd,
      activeSegmentId: 'seg_new',
      activeEngineId: engineId ?? 'acp-default',
      status: 'idle',
      latestSeq: 0,
      createdAt: 1763000000000,
      updatedAt: 1763000500000,
      workspaceId: workspaceId,
    );
    threads.add(created);
    return created;
  }

  @override
  Future<void> sendPrompt(
    String threadId,
    String text, {
    List<PromptImageAttachment> attachments = const [],
    String? clientMessageId,
    String? delivery,
  }) async {
    if (failSendPrompt) {
      throw KiteonClientException('Send rejected by backend', code: 'SEND_ERR');
    }
    sentPrompts.add((threadId: threadId, text: text));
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

Future<({SessionController controller, SendQueueStore queue})> _connectWithFake(
  _HardeningFakeClient Function(KiteonClientOptions opts) factory,
) async {
  final kv = InMemoryKeyValueStore();
  final hostStore = HostStore(kv);
  final queueStore = SendQueueStore(InMemoryBlobStore());
  await queueStore.load();
  final pub = toBase64Url(randomBytes(32));
  final host = HostProfile(
    daemonId: 'd_hardening',
    daemonName: 'Desktop Hub',
    daemonIdentityPub: pub,
    url: 'ws://127.0.0.1:8765/ws',
    addedAt: 1763000000000,
  );
  await hostStore.saveHost(host);
  final ctrl = SessionController(
    hostStore: hostStore,
    sendQueueStore: queueStore,
    clientFactory: factory,
  );
  await ctrl.initialize(autoConnect: false);
  await ctrl.connectSavedHost(host);
  return (controller: ctrl, queue: queueStore);
}

void main() {
  testWidgets(
      'workspace_tab_dropdown wraps scrim in BlockSemantics, panel in FocusScope, and uses kiteonTwoColumnSheetBreakpoint',
      (tester) async {
    const ws = WorkspaceDescriptor(
      workspaceId: 'ws_1',
      title: 'Workspace Alpha',
      cwd: '/repo/alpha',
      kind: 'directory',
    );
    final tabs = [
      const ThreadSummary(
        threadId: 't_1',
        title: 'Tab One',
        cwd: '/repo/alpha',
        activeSegmentId: 's1',
        activeEngineId: 'claude',
        status: 'idle',
        latestSeq: 1,
        createdAt: 1763000000000,
        updatedAt: 1763000100000,
        workspaceId: 'ws_1',
      ),
      const ThreadSummary(
        threadId: 't_2',
        title: 'Tab Two',
        cwd: '/repo/alpha',
        activeSegmentId: 's2',
        activeEngineId: 'claude',
        status: 'idle',
        latestSeq: 1,
        createdAt: 1763000000000,
        updatedAt: 1763000200000,
        workspaceId: 'ws_1',
      ),
    ];

    Future<void> pumpDropdown(Size size) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: KiteonTheme.light(),
          home: MediaQuery(
            data: MediaQueryData(size: size),
            child: Scaffold(
              body: SizedBox(
                width: size.width,
                height: size.height,
                child: WorkspaceTabDropdownPanel(
                  workspace: ws,
                  tabs: tabs,
                  activeThreadId: 't_1',
                  maxHeight: 320,
                  canMutate: true,
                  strings: const KiteonStrings(false),
                  onSelectTab: (_) {},
                  onCreateTab: () {},
                  onDismiss: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    // Above kiteonTwoColumnSheetBreakpoint -> 2 columns
    await pumpDropdown(const Size(kiteonTwoColumnSheetBreakpoint + 40, 500));
    final scrimBlock = tester.widget<BlockSemantics>(
      find.ancestor(
        of: find.byKey(const Key('workspace_tab_dropdown_scrim')),
        matching: find.byType(BlockSemantics),
      ),
    );
    expect(scrimBlock.blocking, isTrue);

    final panelFocus = tester.widget<FocusScope>(
      find
          .ancestor(
            of: find.byKey(const Key('workspace_tab_dropdown_panel')),
            matching: find.byType(FocusScope),
          )
          .first,
    );
    expect(panelFocus.autofocus, isTrue);

    final wideLeft1 =
        tester.getTopLeft(find.byKey(const Key('workspace_tab_item_t_1'))).dx;
    final wideLeft2 =
        tester.getTopLeft(find.byKey(const Key('workspace_tab_item_t_2'))).dx;
    expect(wideLeft2, greaterThan(wideLeft1 + 100));

    // Below kiteonTwoColumnSheetBreakpoint -> 1 column
    await pumpDropdown(const Size(kiteonTwoColumnSheetBreakpoint - 40, 500));
    final narrowLeft1 =
        tester.getTopLeft(find.byKey(const Key('workspace_tab_item_t_1'))).dx;
    final narrowLeft2 =
        tester.getTopLeft(find.byKey(const Key('workspace_tab_item_t_2'))).dx;
    expect((narrowLeft2 - narrowLeft1).abs(), lessThan(1.0));
  });

  testWidgets(
      'Multi-pane tap on empty workspace suspends multi-pane grid to show EmptyWorkspaceView; create-thread validates empty cwd and surfaces failure notice',
      (tester) async {
    final threads = <ThreadSummary>[
      const ThreadSummary(
        threadId: 'thr_1',
        title: 'Thread One',
        cwd: '/repo/one',
        activeSegmentId: 'seg_1',
        activeEngineId: 'claude',
        status: 'idle',
        latestSeq: 0,
        createdAt: 1763000000000,
        updatedAt: 1763000200000,
        connectorName: 'very-long-desktop-connector-label-for-narrow-card-test',
      ),
      const ThreadSummary(
        threadId: 'thr_2',
        title: 'Thread Two',
        cwd: '/repo/one',
        activeSegmentId: 'seg_2',
        activeEngineId: 'claude',
        status: 'idle',
        latestSeq: 0,
        createdAt: 1763000000000,
        updatedAt: 1763000100000,
      ),
    ];
    const emptyWs = WorkspaceDescriptor(
      workspaceId: 'ws_empty',
      title: 'Empty Scratchpad',
      cwd: '/repo/empty',
      kind: 'directory',
    );
    final env = await _connectWithFake(
      (opts) => _HardeningFakeClient(
        opts,
        threads: threads,
        workspaces: const [emptyWs],
        failCreateThread: true,
      ),
    );
    final ctrl = env.controller;
    addTearDown(ctrl.dispose);

    final prefs = UiPrefsController(InMemoryBlobStore());
    await prefs.load();

    tester.view.physicalSize = const Size(1120, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(KiteonApp(controller: ctrl, uiPrefs: prefs));
    await tester.pumpAndSettle();

    // Verify Semantics(selected, button) on wide sidebar thread row
    final rowSem =
        tester.getSemantics(find.byKey(const Key('thread_row_thr_1')));
    expect(rowSem.flagsCollection.isButton, isTrue);

    // Enable 3-pane split grid (2 threads -> slot 2 is _MultiPaneEmptySlot)
    await tester.tap(find.byKey(const Key('multi_pane_layout_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('multi_pane_mode_split3TopTwo')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('multi_pane_cell_0')), findsOneWidget);
    final cellCloseSize =
        tester.getSize(find.byKey(const Key('pane_close_btn_1')));
    expect(cellCloseSize.width, greaterThanOrEqualTo(36.0));
    expect(cellCloseSize.height, greaterThanOrEqualTo(36.0));
    final emptyCloseSize =
        tester.getSize(find.byKey(const Key('pane_close_btn_2')));
    expect(emptyCloseSize.width, greaterThanOrEqualTo(40.0));
    expect(emptyCloseSize.height, greaterThanOrEqualTo(40.0));

    // Selecting empty workspace suspends multi-pane grid so EmptyWorkspaceView shows
    await ctrl.selectWorkspace('ws_empty');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('multi_pane_cell_0')), findsNothing);
    expect(find.byKey(const Key('empty_workspace_view')), findsOneWidget);

    // Test create-thread dialog empty cwd validation & failure SnackBar
    await ctrl.selectWorkspace(null);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('create_thread_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm_create_thread_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('new_thread_cwd_field')), findsOneWidget);
    expect(
      find.text(const KiteonStrings(false).emptyWorkspacePathError),
      findsOneWidget,
    );

    // Enter valid path -> RPC fails -> dialog closes & SnackBar notice shown
    await tester.enterText(
        find.byKey(const Key('new_thread_cwd_field')), '/repo/missing');
    await tester.tap(find.byKey(const Key('confirm_create_thread_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('new_thread_cwd_field')), findsNothing);
    expect(find.byType(SnackBar), findsOneWidget);

    // Narrow 320dp @ 2.0x text scale thread list: zero RenderFlex overflow
    tester.view.physicalSize = const Size(320, 640);
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(
            size: Size(320, 640), textScaler: TextScaler.linear(2.0)),
        child: KiteonApp(controller: ctrl, uiPrefs: prefs),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'TaskHomeShell overlay sidebar clears search query on swipe-close and fold transition',
      (tester) async {
    final threads = [
      const ThreadSummary(
        threadId: 'thr_s1',
        title: 'Alpha Searchable',
        cwd: '/repo/s1',
        activeSegmentId: 'seg_1',
        activeEngineId: 'claude',
        status: 'idle',
        latestSeq: 0,
        createdAt: 1763000000000,
        updatedAt: 1763000200000,
      ),
      const ThreadSummary(
        threadId: 'thr_s2',
        title: 'Beta Target',
        cwd: '/repo/s2',
        activeSegmentId: 'seg_2',
        activeEngineId: 'claude',
        status: 'idle',
        latestSeq: 0,
        createdAt: 1763000000000,
        updatedAt: 1763000100000,
      ),
    ];
    final env = await _connectWithFake(
      (opts) => _HardeningFakeClient(opts, threads: threads),
    );
    final ctrl = env.controller;
    await ctrl.selectThread('thr_s1');
    addTearDown(ctrl.dispose);

    final prefs = UiPrefsController(InMemoryBlobStore());
    await prefs.load();

    // 700dp wide dual-pane -> open search in sidebar
    tester.view.physicalSize = const Size(700, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(KiteonApp(controller: ctrl, uiPrefs: prefs));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('home_search_toggle_btn')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('task_search_field')), 'Alpha');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('thread_row_thr_s2')), findsNothing);

    // Swipe sidebar closed -> search clears cleanly
    await tester.fling(
      find.byKey(const Key('wide_sidebar_swipe_region')),
      const Offset(-250, 0),
      1000,
    );
    await tester.pumpAndSettle();

    // Re-expand sidebar -> both threads visible because search was cleared
    await tester.tap(find.byKey(const Key('toggle_pane_expanded_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('task_search_field')), findsNothing);
    expect(find.byKey(const Key('thread_row_thr_s2')), findsOneWidget);

    // Re-open search, then fold to narrow (390dp) and unfold back to 700dp
    await tester.tap(find.byKey(const Key('home_search_toggle_btn')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('task_search_field')), 'Alpha');
    await tester.pumpAndSettle();

    tester.view.physicalSize = const Size(390, 720);
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(700, 720);
    await tester.pumpAndSettle();
    // Unfold with active conversation auto-collapses sidebar (ADR 0009);
    // re-expand to verify search state was cleared cleanly.
    await tester.tap(find.byKey(const Key('toggle_pane_expanded_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('task_search_field')), findsNothing);
    expect(find.byKey(const Key('thread_row_thr_s2')), findsOneWidget);
  });

  testWidgets(
      'WideTaskWorkspace single swipe-left collapses sidebar once without duplicate haptic or prefs writes',
      (tester) async {
    final threads = [
      const ThreadSummary(
        threadId: 'thr_sw1',
        title: 'Swipe Single Fire',
        cwd: '/repo/sw1',
        activeSegmentId: 'seg_1',
        activeEngineId: 'claude',
        status: 'idle',
        latestSeq: 0,
        createdAt: 1763000000000,
        updatedAt: 1763000200000,
      ),
    ];
    final env = await _connectWithFake(
      (opts) => _HardeningFakeClient(opts, threads: threads),
    );
    final ctrl = env.controller;
    await ctrl.selectThread('thr_sw1');
    addTearDown(ctrl.dispose);

    final store = _CountingBlobStore();
    final prefs = UiPrefsController(store);
    await prefs.load();
    store.writeCount = 0;

    var selectionClicks = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'HapticFeedback.vibrate' &&
          call.arguments == 'HapticFeedbackType.selectionClick') {
        selectionClicks++;
      }
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    });

    tester.view.physicalSize = const Size(760, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(KiteonApp(controller: ctrl, uiPrefs: prefs));
    await tester.pumpAndSettle();

    await tester.fling(
      find.byKey(const Key('wide_sidebar_swipe_region')),
      const Offset(-250, 0),
      1000,
    );
    await tester.pumpAndSettle();

    expect(prefs.dualPaneCollapsed, isTrue);
    expect(selectionClicks, 1);
    expect(store.writeCount, 1);
  });

  testWidgets(
      'PairingPage clipboard banner displays host URL, relay host, and short pubkey fingerprint before connect without token',
      (tester) async {
    final pub = toBase64Url(Uint8List.fromList(List<int>.generate(32, (i) => i + 1)));
    final secretToken = toBase64Url(Uint8List.fromList(List<int>.generate(32, (i) => 200 - i)));
    final uri = buildPairingUri(PairingUriData(
      version: kiteonProtocolVersion,
      url: 'ws://192.168.1.44:8765/ws',
      relayUrl: 'wss://relay.example.org/ws',
      daemonIdentityPub: pub,
      pairingToken: secretToken,
      daemonName: 'Workstation',
    ));

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') {
        return <String, dynamic>{'text': uri};
      }
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    });

    final ctrl = SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
    await ctrl.initialize();
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: PairingPage(
          controller: ctrl,
          strings: const KiteonStrings(false),
          clipboardReader: () async => uri,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('clipboard_pair_banner')), findsOneWidget);
    final preview =
        tester.widget<Text>(find.byKey(const Key('clipboard_pair_preview')));
    final text = preview.data!;
    expect(text, contains('192.168.1.44:8765'));
    expect(text, contains('relay.example.org'));
    expect(text, contains(pub.substring(0, 8)));
    expect(text, isNot(contains(secretToken)));
  });

  testWidgets(
      'ConversationSearchBar caps matches at 200, debounces typing, flushes on close, cancels on dispose, and supports Enter/Shift+Enter',
      (tester) async {
    // 1. Literal cap at 200 matches per entry
    final many = List<String>.filled(260, 'needle').join(' ');
    final ranges = findSearchMatchRanges(many, 'needle', useRegex: false);
    expect(ranges.length, equals(200));

    // 2. Debounce, flush on close, Enter / Shift+Enter, cancel on dispose
    final ctrl = TextEditingController();
    final changes = <String>[];
    var nextCalls = 0;
    var prevCalls = 0;
    var closeCalls = 0;
    var showBar = true;
    late StateSetter outerSetState;

    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              outerSetState = setState;
              if (!showBar) return const SizedBox.shrink();
              return ConversationSearchBar(
                controller: ctrl,
                strings: const KiteonStrings(false),
                useRegex: false,
                activeMatchPosition: 0,
                matchCount: 3,
                errorCode: null,
                debounceDuration: const Duration(milliseconds: 120),
                onChanged: changes.add,
                onToggleRegex: () {},
                onPrev: () => prevCalls++,
                onNext: () => nextCalls++,
                onClose: () => closeCalls++,
              );
            },
          ),
        ),
      ),
    );
    await tester.pump();

    // Debounce: typing does not invoke onChanged before 120ms, fires after 120ms
    await tester.enterText(find.byKey(const Key('conv_search_field')), 'alpha');
    await tester.pump(const Duration(milliseconds: 50));
    expect(changes, isEmpty);
    await tester.pump(const Duration(milliseconds: 80));
    expect(changes, equals(['alpha']));

    // Enter -> onNext, Shift+Enter -> onPrev
    await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(nextCalls, equals(1));

    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(prevCalls, equals(1));

    // Close flushes pending debounced input immediately
    await tester.enterText(find.byKey(const Key('conv_search_field')), 'beta');
    await tester.pump(const Duration(milliseconds: 20));
    expect(changes, equals(['alpha']));
    await tester.tap(find.byKey(const Key('conv_search_close_btn')));
    await tester.pump();
    expect(changes, equals(['alpha', 'beta']));
    expect(closeCalls, equals(1));

    // Dispose cancels pending debounce timer cleanly
    await tester.enterText(find.byKey(const Key('conv_search_field')), 'gamma');
    await tester.pump(const Duration(milliseconds: 20));
    outerSetState(() => showBar = false);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(changes, equals(['alpha', 'beta']));
    ctrl.dispose();
  });

  testWidgets(
      'SlashCommandMenu keyboard ArrowDown/ArrowUp/Tab and applySlashCommandSelection preserve trailing draft text',
      (tester) async {
    const cmds = [
      SlashCommandInfo(name: 'plan', description: 'Create plan'),
      SlashCommandInfo(name: 'review', description: 'Review diff'),
      SlashCommandInfo(name: 'test', description: 'Run tests'),
    ];
    const value = TextEditingValue(
      text: '/ fix bug',
      selection: TextSelection.collapsed(offset: 1),
    );
    expect(
      filterSlashCommands(value.text, cmds,
              cursorOffset: value.selection.baseOffset)
          .length,
      equals(3),
    );

    SlashCommandInfo? picked;
    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: Scaffold(
          body: Column(
            children: [
              const TextField(autofocus: true),
              SlashCommandMenu(
                matches: cmds,
                strings: const KiteonStrings(false),
                onSelect: (c) => picked = c,
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // ArrowDown twice -> 'test', ArrowUp once -> 'review', Tab -> select 'review'
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(picked?.name, equals('review'));

    final applied = applySlashCommandSelection(value, picked!.name);
    expect(applied.text, equals('/review fix bug'));
    expect(applied.selection.baseOffset, equals('/review '.length));
  });

  testWidgets(
      'ConversationPane: prompt reuse Undo, send error SnackBar, queue edit unsupported-image requeue, +/slash prepend, and tool copy >= 36dp',
      (tester) async {
    final threads = [
      const ThreadSummary(
        threadId: 'thr_img',
        title: 'Image Thread',
        cwd: '/repo/a',
        activeSegmentId: 'seg_a',
        activeEngineId: 'claude',
        status: 'idle',
        latestSeq: 2,
        createdAt: 1763000000000,
        updatedAt: 1763000200000,
      ),
      const ThreadSummary(
        threadId: 'thr_noimg',
        title: 'Text Only Thread',
        cwd: '/repo/b',
        activeSegmentId: 'seg_b',
        activeEngineId: 'textonly',
        status: 'idle',
        latestSeq: 1,
        createdAt: 1763000000000,
        updatedAt: 1763000100000,
      ),
    ];
    final env = await _connectWithFake(
      (opts) => _HardeningFakeClient(
        opts,
        threads: threads,
        engines: const [
          EngineDescriptor(
            id: 'claude',
            name: 'Claude',
            capabilities: EngineRuntimeCapabilities(supportsImages: true),
          ),
          EngineDescriptor(
            id: 'textonly',
            name: 'TextOnly',
            capabilities: EngineRuntimeCapabilities(supportsImages: false),
          ),
        ],
        failSendPrompt: true,
      )..historyByThread['thr_img'] = [
          const EventRecord(
            seq: 1,
            ts: 1763000001000,
            threadId: 'thr_img',
            segmentId: 'seg_a',
            kind: 'user_message',
            payload: {'text': 'Previous prompt to reuse'},
          ),
          const EventRecord(
            seq: 2,
            ts: 1763000002000,
            threadId: 'thr_img',
            segmentId: 'seg_a',
            kind: 'tool_call',
            payload: {
              'toolCallId': 'tc_copy_1',
              'title': 'Run check',
              'status': 'completed',
              'rawOutput': 'hello output',
            },
          ),
        ],
    );
    final ctrl = env.controller;
    final queue = env.queue;
    await ctrl.selectThread('thr_img');
    addTearDown(ctrl.dispose);

    final promptCtrl = TextEditingController(text: 'keep unsent draft');
    addTearDown(promptCtrl.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: Scaffold(
          body: ConversationPane(
            controller: ctrl,
            promptController: promptCtrl,
            strings: const KiteonStrings(false),
            showBackButton: true,
            autoDrainQueue: false,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 1. + -> Slash command on non-empty draft preserves text and sets cursor to 1
    await tester.tap(find.byKey(const Key('composer_add_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('add_slash_command_btn')));
    await tester.pumpAndSettle();
    expect(promptCtrl.text, equals('/ keep unsent draft'));
    expect(promptCtrl.selection.baseOffset, equals(1));

    // 2. Prompt reuse shows Undo SnackBar and Undo restores prior draft
    promptCtrl.text = 'unsent work';
    await tester.longPress(find.text('Previous prompt to reuse'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('user_action_reuse')));
    await tester.pumpAndSettle();
    expect(promptCtrl.text, equals('Previous prompt to reuse'));
    expect(find.byType(SnackBar), findsOneWidget);
    await tester.tap(find.text(const KiteonStrings(false).undoAction));
    await tester.pumpAndSettle();
    expect(promptCtrl.text, equals('unsent work'));

    // 3. Failed sendPrompt shows SnackBar notice
    await tester.tap(find.byKey(const Key('send_prompt_btn')));
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsOneWidget);
    ScaffoldMessenger.of(tester.element(find.byType(ConversationPane)))
        .removeCurrentSnackBar();
    await tester.pump();

    // 4. tool output copy button hit target >= 36x36 when tool output visible
    await tester.tap(find.byKey(const Key('tool_row_tc_copy_1')));
    await tester.pumpAndSettle();
    final copySize =
        tester.getSize(find.byKey(const Key('copy_tool_output_tc_copy_1')));
    expect(copySize.width, greaterThanOrEqualTo(36.0));
    expect(copySize.height, greaterThanOrEqualTo(36.0));

    // 5. Queue edit on thread without image capability requeues item and shows notice
    await ctrl.selectThread('thr_noimg');
    await tester.pumpAndSettle();
    final queued = await ctrl.enqueuePrompt(
      'Queued with image',
      threadId: 'thr_noimg',
      attachments: [
        PromptImageAttachment(
          mimeType: 'image/png',
          data: base64Encode(_samplePngBytes),
          fileName: 'shot.png',
        ),
      ],
    );
    expect(queued, isNotNull);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(Key('queue_edit_${queued!.id}')));
    await tester.pumpAndSettle();
    expect(queue.itemsFor(ctrl.activeHostKey!, 'thr_noimg').length, equals(1));
    expect(
      find.text(const KiteonStrings(false).queueEditAttachmentsUnsupportedError),
      findsOneWidget,
    );
  });

  testWidgets(
      'InteractionBanner(compactMode: true) keeps Approve/Reject reachable at low height without overflow',
      (tester) async {
    const perm = PendingPermission(
      requestId: 'perm_low_h',
      threadId: 'thr_1',
      segmentId: 'seg_1',
      createdAt: 1763000000000,
      title:
          'Apply large diff across multiple workspace modules with detailed instructions',
      locations: [
        '/repo/src/a.dart',
        '/repo/src/b.dart',
        '/repo/src/c.dart',
        '/repo/src/d.dart',
      ],
      rawInput: {
        'command':
            'dart test --reporter expanded --concurrency=4 test/unit/all_tests.dart',
        'cwd': '/repo/packages/core',
      },
      options: [
        PermissionOption(
            optionId: 'allow_once', name: 'Allow once', kind: 'allow_once'),
        PermissionOption(
            optionId: 'reject_once', name: 'Reject', kind: 'reject_once'),
      ],
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 340,
              height: 150,
              child: InteractionBanner(
                permission: perm,
                strings: const KiteonStrings(false),
                busy: false,
                codeHighlightEnabled: false,
                compactMode: true,
                maxCardHeight: 150,
                maxDiffHeight: 56,
                onOpenFullDiff: (_) {},
                onSelect: (_) {},
                onSubmitAnswers: (_, {optionId}) {},
                onCancel: () {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('perm_opt_allow_once')), findsOneWidget);
    expect(find.byKey(const Key('perm_opt_reject_once')), findsOneWidget);
  });

  testWidgets(
      'MarkdownView splits completed blocks outside fences, keeps code block keys stable while streaming, and Annotator + SubagentRow/DetailSheet hardening',
      (tester) async {
    // 1. splitCompletedMarkdownBlocks never splits inside open fences
    final openFenceDoc =
        '${'Paragraph one. ' * 25}\n\n```dart\nvoid f() {\n\n  print(1);\n';
    final split = splitCompletedMarkdownBlocks(openFenceDoc, minChunkChars: 100);
    expect(split.completed, isNotEmpty);
    expect(split.trailing, startsWith('```dart'));

    // 2. Code block keys stay stable when preceding streaming prose splits out
    final block1 =
        '${'Intro section text. ' * 26}\n\n```dart\nfinal x = 42;\n```\n\n';
    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: KiteonMarkdownView(
              data: block1,
              strings: const KiteonStrings(false),
              streaming: true,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final keyBefore = find.byWidgetPredicate(
      (w) =>
          w.key is ValueKey<String> &&
          (w.key! as ValueKey<String>).value.startsWith('code_block_dart_'),
    );
    expect(keyBefore, findsOneWidget);
    final savedKey = tester.widget(keyBefore).key;

    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: KiteonMarkdownView(
              data: '${block1}More streamed trailing lines...',
              strings: const KiteonStrings(false),
              streaming: true,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(savedKey!), findsOneWidget);

    // 3. ImageAnnotatorPage draws via AnnotationRepaintNotifier without errors
    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: ImageAnnotatorPage(
          imageBytes: _samplePngBytes,
          strings: const KiteonStrings(false),
        ),
      ),
    );
    await tester.pump();
    final paintFinder = find.byType(GestureDetector).last;
    await tester.drag(paintFinder, const Offset(40, 20));
    await tester.pump();
    expect(tester.takeException(), isNull);

    // 4. SubagentRow respects toolDetailsDisplayMode and exposes Semantics(button, expanded)
    const subEntry = TimelineEntry(
      id: 'sub_1',
      seq: 5,
      kind: TimelineEntryKind.toolCall,
      toolName: 'invoke_subagent',
      title: 'Research helper',
      status: 'completed',
      subagent: SubagentInfo(
        agentType: 'research',
        title: 'Research helper',
        steps: [
          SubagentStepEntry(
            id: 'st_1',
            kind: 'tool',
            title: 'Read README',
            status: 'completed',
          ),
        ],
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: Scaffold(
          body: SubagentRow(
            entry: subEntry,
            turnRunning: false,
            strings: const KiteonStrings(false),
            codeHighlightEnabled: false,
            isSearchTarget: false,
            manualOpen: null,
            toolDetailsDisplayMode: ToolDetailsDisplayMode.expanded,
            onToggle: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Read README'), findsOneWidget);
    final subSem =
        tester.getSemantics(find.byKey(const Key('subagent_row_sub_1')));
    expect(subSem.flagsCollection.isButton, isTrue);
    expect(subSem.flagsCollection.isExpanded, equals(ui.Tristate.isTrue));

    // 5. SubagentDetailSheet skips redundant setState when entry/state unchanged
    final notifier = ValueNotifier<int>(0);
    addTearDown(notifier.dispose);
    var resolveCalls = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: Scaffold(
          body: SubagentDetailSheet(
            entry: subEntry,
            badge: 'Subagent',
            headline: 'Researcher',
            running: false,
            failed: false,
            strings: const KiteonStrings(false),
            codeHighlightEnabled: false,
            embedded: true,
            liveListenable: notifier,
            liveResolver: (snap) {
              resolveCalls++;
              return (entry: snap, turnRunning: false);
            },
          ),
        ),
      ),
    );
    await tester.pump();
    final initialCalls = resolveCalls;
    notifier.value++;
    await tester.pump();
    expect(resolveCalls, equals(initialCalls + 1));
    expect(tester.takeException(), isNull);
  });
}
