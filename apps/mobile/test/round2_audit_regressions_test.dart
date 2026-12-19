import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/app_lock.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/send_queue_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/ui/app_lock_gate.dart';
import 'package:kiteon_mobile/ui/conversation_pane.dart';
import 'package:kiteon_mobile/ui/conversation_search.dart';
import 'package:kiteon_mobile/ui/kiteon_app.dart';
import 'package:kiteon_mobile/ui/qr_scan_page.dart';

Color _compositeOver(Color fg, Color bg) {
  final a = fg.a;
  final r = fg.r * a + bg.r * (1.0 - a);
  final g = fg.g * a + bg.g * (1.0 - a);
  final b = fg.b * a + bg.b * (1.0 - a);
  return Color.from(alpha: 1.0, red: r, green: g, blue: b);
}

double _contrastRatio(Color fg, Color bg) {
  final effectiveFg = fg.a < 1.0 ? _compositeOver(fg, bg) : fg;
  final l1 = effectiveFg.computeLuminance();
  final l2 = bg.computeLuminance();
  final hi = math.max(l1, l2);
  final lo = math.min(l1, l2);
  return (hi + 0.05) / (lo + 0.05);
}

/// Fake client that mirrors real Kiteon daemon wire ordering:
/// `sync_batch` arrives on [syncBatches] BEFORE [subscribeThread]'s Future completes.
class _RealDaemonOrderFakeClient extends KiteonClient {
  _RealDaemonOrderFakeClient(super.options, {this.connectGate});

  final Completer<ServerReadyInfo>? connectGate;
  final StreamController<EventRecord> _events = StreamController<EventRecord>.broadcast();
  final StreamController<SyncBatch> _sync = StreamController<SyncBatch>.broadcast();
  final StreamController<ThreadSummary> _updates = StreamController<ThreadSummary>.broadcast();
  final StreamController<String> _deletes = StreamController<String>.broadcast();
  final StreamController<KiteonConnectionState> _states = StreamController<KiteonConnectionState>.broadcast();

  bool _connected = false;
  int _nextId = 2;
  final List<ThreadSummary> threads = [
    const ThreadSummary(
      threadId: 'thr_1',
      title: 'Thread One',
      cwd: '/workspace/app',
      activeSegmentId: 'seg_1',
      activeEngineId: 'agy',
      status: 'idle',
      latestSeq: 1,
      createdAt: 1000,
      updatedAt: 1000,
    ),
  ];
  final List<String> unsubscribed = [];
  final List<({String threadId, String text})> sentPrompts = [];

  @override
  Stream<EventRecord> get events => _events.stream;
  @override
  Stream<SyncBatch> get syncBatches => _sync.stream;
  @override
  Stream<ThreadSummary> get threadUpdates => _updates.stream;
  @override
  Stream<String> get threadDeletes => _deletes.stream;
  @override
  Stream<KiteonConnectionState> get connectionStates => _states.stream;
  @override
  bool get isConnected => _connected;

  @override
  Future<ServerReadyInfo> connect() async {
    if (connectGate != null) {
      final res = await connectGate!.future;
      _connected = true;
      _states.add(KiteonConnectionState.connected);
      return res;
    }
    _connected = true;
    _states.add(KiteonConnectionState.connected);
    return const ServerReadyInfo(daemonId: 'd_real', daemonName: 'Real Order Host', paired: true);
  }

  @override
  Future<List<ThreadSummary>> listThreads() async => List<ThreadSummary>.of(threads);

  @override
  Future<EngineCatalog> listEngines() async => const EngineCatalog(
        engines: [EngineDescriptor(id: 'agy', name: 'Antigravity (agy)', isDefault: true)],
        defaultEngineId: 'agy',
      );

  @override
  Future<ThreadSummary> createThread({
    required String cwd,
    String? engineId,
    String? modelId,
    String? title,
    String? workspaceId,
  }) async {
    final tid = 'thr_${_nextId++}';
    final created = ThreadSummary(
      threadId: tid,
      title: title ?? 'Created $tid',
      cwd: cwd,
      activeSegmentId: 'seg_$tid',
      activeEngineId: engineId ?? 'agy',
      status: 'idle',
      latestSeq: 0,
      createdAt: 2000,
      updatedAt: 2000,
    );
    threads.insert(0, created);
    return created;
  }

  @override
  Future<SyncBatch> subscribeThread(String threadId, {int afterSeq = 0, String? syncEpoch}) async {
    final summary = threads.firstWhere((t) => t.threadId == threadId);
    final batch = SyncBatch(
      threadId: threadId,
      thread: summary,
      segments: const [],
      events: const [],
      latestSeq: summary.latestSeq,
      pendingPermissions: const [],
      config: const SessionConfigSnapshot(configOptions: [], availableCommands: []),
    );
    // Real daemon ordering: broadcast stream delivers sync_batch BEFORE Future returns.
    _sync.add(batch);
    await Future<void>.delayed(Duration.zero);
    return batch;
  }

  @override
  Future<void> unsubscribeThread(String threadId) async {
    unsubscribed.add(threadId);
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
  Future<void> dispose() async {
    _connected = false;
    await _events.close();
    await _sync.close();
    await _updates.close();
    await _deletes.close();
    await _states.close();
    await super.dispose();
  }
}

void main() {
  test('Round 2 #T2-1, #T2-2, #T2-6: Real-daemon sync_batch ordering drains queue, createThread unsubscribes previous thread, removeSavedHost resets connecting',
      () async {
    final hostStore = HostStore(InMemoryKeyValueStore());
    final queueStore = SendQueueStore(InMemoryBlobStore());
    await queueStore.load();

    final dpkA = toBase64Url(randomBytes(32));
    final dpkB = toBase64Url(randomBytes(32));
    final hostA = HostProfile(
      daemonId: 'd_a',
      daemonName: 'Host A',
      url: 'ws://127.0.0.1:9001/ws',
      daemonIdentityPub: dpkA,
      addedAt: 1,
    );
    final hostB = HostProfile(
      daemonId: 'd_b',
      daemonName: 'Host B',
      url: 'ws://127.0.0.1:9002/ws',
      daemonIdentityPub: dpkB,
      addedAt: 2,
    );
    await hostStore.saveHost(hostA);
    await hostStore.saveHost(hostB);

    final hostBGate = Completer<ServerReadyInfo>();
    final clients = <_RealDaemonOrderFakeClient>[];

    final ctrl = SessionController(
      hostStore: hostStore,
      sendQueueStore: queueStore,
      clientFactory: (opts) {
        final gate = opts.pinnedDaemonIdentityPub == dpkB ? hostBGate : null;
        final c = _RealDaemonOrderFakeClient(opts, connectGate: gate);
        clients.add(c);
        return c;
      },
    );
    await ctrl.initialize();

    // Queue a prompt on Host A / thr_1 BEFORE subscribing so real-daemon sync_batch ordering triggers auto-drain
    await queueStore.enqueue(hostKey: dpkA, threadId: 'thr_1', text: 'Auto-drain over real daemon');
    expect(await ctrl.connectSavedHost(hostA), isTrue);
    final clientA = clients.last;

    await ctrl.selectThread('thr_1');
    for (var i = 0; i < 6; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(
      clientA.sentPrompts.any((p) => p.threadId == 'thr_1' && p.text == 'Auto-drain over real daemon'),
      isTrue,
      reason: 'Queued prompt MUST auto-drain even when sync_batch fires on broadcast stream before subscribeThread resolves',
    );
    expect(queueStore.itemsFor(dpkA, 'thr_1'), isEmpty);

    // #T2-2: createThread must unsubscribe previous thread (`thr_1`) so it stops receiving events / draining
    await ctrl.createThread('/workspace/new');
    expect(clientA.unsubscribed, contains('thr_1'));
    await queueStore.enqueue(hostKey: dpkA, threadId: 'thr_1', text: 'Must stay queued on old thread');
    await ctrl.triggerQueueDrain('thr_1');
    expect(queueStore.itemsFor(dpkA, 'thr_1').length, equals(1));

    // #T2-6: Host switch to Host B -> remove Host B while connecting -> connectionState MUST reset to disconnected
    final switchFut = ctrl.connectSavedHost(hostB);
    await Future<void>.delayed(Duration.zero);
    expect(ctrl.connectionState, KiteonConnectionState.connecting);
    await ctrl.removeSavedHost(dpkB);
    expect(ctrl.connectionState, KiteonConnectionState.disconnected);
    hostBGate.complete(const ServerReadyInfo(daemonId: 'd_b', daemonName: 'Host B', paired: true));
    expect(await switchFut, isFalse);

    ctrl.dispose();
  });

  test('Round 2 #T3-1, #T3-4, #T3-5: ReDoS guard blocks chained alternations and backreferences while allowing lazy quantifiers',
      () {
    // Chained unquantified alternations: (a|aa) repeated 25 times -> exponential backtracking blocked
    expect(isPotentiallyUnsafeRegex('${'(a|aa)' * 25}!'), isTrue);
    // Backreferences (numbered & named) -> polynomial/exponential backtracking blocked
    expect(isPotentiallyUnsafeRegex(r'(a+)\1b'), isTrue);
    expect(isPotentiallyUnsafeRegex(r'(?<g>a+)\k<g>b'), isTrue);
    // Lazy quantifiers (`*?`, `+?`, `{1,3}?`) MUST NOT inflate optionalCount
    expect(isPotentiallyUnsafeRegex('a?b?c?d?.*?'), isFalse);
    expect(isPotentiallyUnsafeRegex('a?b?c?d?bar{1,3}?'), isFalse);
    expect(isPotentiallyUnsafeRegex('(foo|bar|baz)'), isFalse);
  });

  test('Round 2 #T3-9: Light-mode running/warning status token meets WCAG AA (>= 4.5:1) contrast', () {
    final light = AppThemeSpec.light.colors;
    expect(_contrastRatio(light.running, light.card), greaterThanOrEqualTo(4.5));
    expect(_contrastRatio(light.running, light.background), greaterThanOrEqualTo(4.5));
    expect(_contrastRatio(light.warning, light.card), greaterThanOrEqualTo(4.5));
  });

  testWidgets('Round 2 #T3-2 & #T3-3: 600dp dual-pane narrow header and ultra-tight 360x260 @ 1.4x scale with PermissionBanner + QueueStrip + search error have zero overflow',
      (tester) async {
    final hostStore = HostStore(InMemoryKeyValueStore());
    final queueStore = SendQueueStore(InMemoryBlobStore());
    await queueStore.load();

    final ctrl = SessionController(hostStore: hostStore, sendQueueStore: queueStore);
    await ctrl.initialize();
    await ctrl.enterDemoMode();
    final waitThread = ctrl.threads.firstWhere((t) => t.status == 'waiting_permission');
    await ctrl.selectThread(waitThread.threadId);
    await queueStore.enqueue(hostKey: 'demo', threadId: waitThread.threadId, text: 'Queued task A');
    await queueStore.enqueue(hostKey: 'demo', threadId: waitThread.threadId, text: 'Queued task B');

    // 1. 600dp dual-pane shell (right pane ~279dp wide) at 1.2x text scale -> zero horizontal overflow
    tester.view.physicalSize = const Size(600, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(600, 800), textScaler: TextScaler.linear(1.2)),
        child: KiteonApp(controller: ctrl),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('wide_dual_pane_shell')), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 2. Ultra-tight 360x260 ConversationPane at 1.4x text scale with PermissionBanner + QueueStrip + search regex error
    final promptCtrl = TextEditingController();
    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: MediaQuery(
          data: const MediaQueryData(size: Size(360, 260), textScaler: TextScaler.linear(1.4)),
          child: Scaffold(
            body: SizedBox(
              width: 360,
              height: 260,
              child: ConversationPane(
                controller: ctrl,
                promptController: promptCtrl,
                strings: const KiteonStrings(false),
                showBackButton: true,
                autoDrainQueue: false,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // Open search bar & toggle regex mode + enter unsafe regex to trigger error row too
    await tester.tap(find.byKey(const Key('toggle_search_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('conv_search_regex_btn')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('conv_search_field')), '(a+)+b');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('conv_search_error')), findsOneWidget);
    expect(tester.takeException(), isNull);

    promptCtrl.dispose();
    ctrl.dispose();
  });

  testWidgets('Round 2 #T3-6: AppLockGate preserves child widget subtree & EditableTextState across inactive/resumed privacy shield',
      (tester) async {
    final appLock = AppLockController(InMemoryKeyValueStore(), onScreenSecurityChanged: (_) {});
    await appLock.load();
    await appLock.enablePin('1234');
    // Unlock so app is active, then exercise transient AppLifecycleState.inactive -> resumed
    expect(appLock.verifyAndUnlock('1234'), PinUnlockStatus.unlocked);

    final fieldCtrl = TextEditingController(text: 'keep my draft state');
    final fieldFocus = FocusNode();

    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        builder: (context, child) => AppLockGate(
          appLock: appLock,
          strings: const KiteonStrings(false),
          child: child ?? const SizedBox.shrink(),
        ),
        home: Scaffold(
          body: TextField(
            key: const Key('focus_probe_field'),
            controller: fieldCtrl,
            focusNode: fieldFocus,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    fieldFocus.requestFocus();
    await tester.pump();
    final stateBefore = tester.state<EditableTextState>(find.byType(EditableText));

    // Transient inactive shows privacy shield without unmounting child subtree
    appLock.onAppInactive();
    await tester.pump();
    expect(find.byKey(const Key('app_privacy_shield')), findsOneWidget);

    appLock.onAppResumed();
    await tester.pump();
    expect(find.byKey(const Key('app_privacy_shield')), findsNothing);
    final stateAfter = tester.state<EditableTextState>(find.byType(EditableText));
    expect(identical(stateBefore, stateAfter), isTrue);

    fieldFocus.dispose();
    fieldCtrl.dispose();
    appLock.dispose();
  });

  testWidgets('Round 2 #T2-5: QrScanPage shows invalid-URI hint + Retry (not qrCameraUnavailable) when native scanner returns non-pairing QR',
      (tester) async {
    const qrChannel = MethodChannel('dev.kiteon/qr_scanner');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      qrChannel,
      (call) async => 'https://example.com/not-a-kiteon-pair-uri',
    );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(qrChannel, null);
    });

    const strings = KiteonStrings(false);
    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: const QrScanPage(strings: strings),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('qr_invalid_hint')), findsOneWidget);
    expect(find.text(strings.retry), findsOneWidget);
    expect(find.text(strings.qrCameraUnavailable), findsNothing);
  });
}
