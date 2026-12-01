import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/app_lock.dart';
import 'package:kiteon_mobile/core/error_format.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/notify/notification_service.dart';
import 'package:kiteon_mobile/state/draft_store.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/lifecycle_manager.dart';
import 'package:kiteon_mobile/state/local_cache.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/state/ui_prefs.dart';
import 'package:kiteon_mobile/ui/kiteon_app.dart';

class _DropReconnectClient extends KiteonClient {
  _DropReconnectClient(
    super.options, {
    required this.onConnectAttempt,
    this.failWith,
    this.onListThreads,
    this.onSubscribeThread,
  });

  final VoidCallback onConnectAttempt;
  final Object? failWith;
  final Future<List<ThreadSummary>> Function()? onListThreads;
  final Future<SyncBatch> Function(String threadId, int afterSeq)? onSubscribeThread;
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

  void simulateUnexpectedDrop() {
    _connected = false;
    _st.add(KiteonConnectionState.disconnected);
  }

  @override
  Future<ServerReadyInfo> connect() async {
    onConnectAttempt();
    if (failWith != null) {
      throw failWith!;
    }
    _connected = true;
    _st.add(KiteonConnectionState.connected);
    return const ServerReadyInfo(daemonId: 'd_auto', daemonName: 'Auto Host', paired: true);
  }

  @override
  Future<List<ThreadSummary>> listThreads() async {
    if (onListThreads != null) return onListThreads!();
    return const [];
  }

  @override
  Future<SyncBatch> subscribeThread(String threadId, {int afterSeq = 0, String? syncEpoch}) async {
    if (onSubscribeThread != null) return onSubscribeThread!(threadId, afterSeq);
    final summary = ThreadSummary(
      threadId: threadId,
      cwd: '/workspace/demo',
      title: 'Demo',
      activeEngineId: 'agy',
      activeSegmentId: 'seg_1',
      status: 'idle',
      latestSeq: 0,
      createdAt: 1,
      updatedAt: 1,
    );
    return SyncBatch(
      threadId: threadId,
      thread: summary,
      segments: const [],
      events: const [],
      latestSeq: 0,
      pendingPermissions: const [],
      config: const SessionConfigSnapshot(),
    );
  }

  @override
  Future<EngineCatalog> listEngines() async => const EngineCatalog(engines: [], defaultEngineId: '');

  @override
  Future<void> dispose() async {
    _connected = false;
    await _ev.close();
    await _sync.close();
    await _upd.close();
    await _st.close();
    await super.dispose();
  }
}

void main() {
  test('formatUserFriendlyError localizes common network/auth exceptions cleanly in EN and ZH', () {
    const en = KiteonStrings(false);
    const zh = KiteonStrings(true);

    expect(formatUserFriendlyError('KiteonClientException(MITM_KEY_MISMATCH: bad)', en), contains('MITM'));
    expect(formatUserFriendlyError('KiteonClientException(MITM_KEY_MISMATCH: bad)', zh), contains('中间人'));
    expect(formatUserFriendlyError('KiteonClientException(INVALID_PAIRING_TOKEN: exp)', zh), contains('配对码'));
    expect(formatUserFriendlyError('KiteonClientException(CONNECT_TIMEOUT: timed out)', en), contains('timed out'));
    expect(formatUserFriendlyError('SocketException: Connection refused', zh), contains('切换电脑'));
    expect(formatUserFriendlyError('KiteonClientException(CUSTOM: Something broke)', en), equals('Something broke'));

    // Flash review P2-3 regressions: preserve unrelated ')', rate-limit vs unauthorized,
    // RPC timeout vs connect timeout, TLS/version/crypto errors, line/length cap.
    expect(formatUserFriendlyError('KiteonClientException: Bad input (1)', en), equals('Bad input (1)'));
    expect(
      formatUserFriendlyError('KiteonClientException(UNAUTHORIZED: Too many concurrent or frequent handshakes)', en),
      equals(en.errRateLimited),
    );
    expect(
      formatUserFriendlyError('KiteonClientException(TIMEOUT: Request send_prompt timed out)', en),
      equals(en.errRequestTimeout),
    );
    expect(
      formatUserFriendlyError('HandshakeException: CERTIFICATE_VERIFY_FAILED', zh),
      equals(zh.errTlsHandshake),
    );
    expect(
      formatUserFriendlyError('KiteonClientException(UNSUPPORTED_VERSION: v99)', en),
      equals(en.errUnsupportedVersion),
    );
    expect(
      formatUserFriendlyError('KiteonCryptoException: malformed base64url', zh),
      equals(zh.errInvalidPairingUri),
    );
    expect(
      formatUserFriendlyError('Cannot switch engine while a turn is in progress', zh),
      equals(zh.engineBusyHint),
    );
    expect(
      formatUserFriendlyError('First line error\n#0 stack frame\n#1 internal', en),
      equals('First line error'),
    );
    final longRaw = 'X' * 250;
    expect(formatUserFriendlyError(longRaw, en).length, lessThanOrEqualTo(180));
  });

  test('Auto-reconnect retries with backoff on unexpected foreground drop, pauses when backgrounded, stops on MITM',
      () async {
    final kv = InMemoryKeyValueStore();
    var attempts = 0;
    _DropReconnectClient? latestClient;
    Object? nextFail;

    final controller = SessionController(
      hostStore: HostStore(kv),
      autoReconnectDelays: const [
        Duration(milliseconds: 30),
        Duration(milliseconds: 60),
      ],
      clientFactory: (opts) {
        final c = _DropReconnectClient(
          opts,
          onConnectAttempt: () => attempts += 1,
          failWith: nextFail,
        );
        latestClient = c;
        return c;
      },
    );
    addTearDown(controller.dispose);
    await controller.initialize();

    final dpk = toBase64Url(randomBytes(32));
    final uri = buildPairingUri(PairingUriData(
      version: kiteonProtocolVersion,
      url: 'ws://192.168.1.10:8765/ws',
      daemonIdentityPub: dpk,
      pairingToken: toBase64Url(randomBytes(32)),
      daemonName: 'Auto Host',
    ));

    expect(await controller.pairAndConnect(uri), isTrue);
    expect(attempts, equals(1));

    // Unexpected drop while foregrounded -> auto-reconnects after 30ms backoff
    latestClient!.simulateUnexpectedDrop();
    await Future<void>.delayed(Duration.zero);
    expect(controller.isAutoReconnecting, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(attempts, equals(2));
    expect(controller.isConnected, isTrue);

    // Backgrounded drop must NOT schedule auto-reconnect
    controller.setForegrounded(false);
    latestClient!.simulateUnexpectedDrop();
    await Future<void>.delayed(Duration.zero);
    expect(controller.isAutoReconnecting, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(attempts, equals(2));

    // Foreground again + MITM error must immediately halt auto-reconnect
    controller.setForegrounded(true);
    nextFail = KiteonClientException('Key mismatch', code: 'MITM_KEY_MISMATCH');
    expect(await controller.reconnectAndSync(), isFalse);
    expect(controller.isAutoReconnecting, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(attempts, equals(3));
  });

  test('HostStore.updateHost & SessionController.updateSavedHost preserve pinned key and reconnect on URL change',
      () async {
    final kv = InMemoryKeyValueStore();
    final connectedUrls = <String>[];

    final controller = SessionController(
      hostStore: HostStore(kv),
      clientFactory: (opts) {
        connectedUrls.add(opts.url);
        return _DropReconnectClient(opts, onConnectAttempt: () {});
      },
    );
    addTearDown(controller.dispose);
    await controller.initialize();

    final dpk = toBase64Url(randomBytes(32));
    final uri = buildPairingUri(PairingUriData(
      version: kiteonProtocolVersion,
      url: 'ws://192.168.1.10:8765/ws',
      daemonIdentityPub: dpk,
      pairingToken: toBase64Url(randomBytes(32)),
      daemonName: 'Old Name',
    ));

    expect(await controller.pairAndConnect(uri), isTrue);
    expect(connectedUrls, equals(['ws://192.168.1.10:8765/ws']));

    // Invalid non-ws URL rejected cleanly
    expect(
      await controller.updateSavedHost(
        daemonIdentityPub: dpk,
        daemonName: 'Bad',
        url: 'http://not-ws',
      ),
      isFalse,
    );

    // Valid IP update preserves pinned daemonIdentityPub and auto-connects to new URL
    expect(
      await controller.updateSavedHost(
        daemonIdentityPub: dpk,
        daemonName: 'Studio Desktop',
        url: 'ws://192.168.1.99:8765/ws',
      ),
      isTrue,
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(controller.savedHosts.single.daemonIdentityPub, equals(dpk));
    expect(controller.savedHosts.single.daemonName, equals('Studio Desktop'));
    expect(controller.savedHosts.single.url, equals('ws://192.168.1.99:8765/ws'));
    expect(connectedUrls.last, equals('ws://192.168.1.99:8765/ws'));
  });

  testWidgets(
    'Polish Batch B UI: empty thread starter, copy reply, long-press user reuse, pull-to-refresh, host edit dialog & 360dp @ 1.4x zero overflow',
    (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      tester.platformDispatcher.textScaleFactorTestValue = 1.4;
      addTearDown(() {
        tester.platformDispatcher.clearTextScaleFactorTestValue();
        tester.view.reset();
      });

      String? lastClipboard;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            lastClipboard = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null),
      );

      final kv = InMemoryKeyValueStore();
      final hostStore = HostStore(kv);
      final dpk = toBase64Url(randomBytes(32));
      await hostStore.saveHost(HostProfile(
        daemonId: 'daemon_home',
        daemonName: 'Home PC',
        url: 'ws://192.168.1.20:8765/ws',
        daemonIdentityPub: dpk,
        addedAt: 1,
      ));

      final prefs = UiPrefsController(InMemoryBlobStore());
      addTearDown(prefs.dispose);
      final controller = SessionController(hostStore: hostStore);
      addTearDown(controller.dispose);
      await controller.initialize();

      await tester.pumpWidget(KiteonApp(controller: controller, uiPrefs: prefs));
      await tester.pumpAndSettle();

      // 1. Open Host Switcher & edit saved host name/URL in place
      await tester.tap(find.byKey(const Key('host_switcher_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('edit_host_btn_daemon_home')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('edit_host_name_field')), 'Workstation');
      await tester.enterText(find.byKey(const Key('edit_host_url_field')), 'ws://192.168.1.88:8765/ws');
      await tester.tap(find.byKey(const Key('confirm_edit_host_btn')));
      await tester.pumpAndSettle();
      expect(controller.savedHosts.single.daemonName, equals('Workstation'));
      expect(controller.savedHosts.single.url, equals('ws://192.168.1.88:8765/ws'));

      // Switch to Demo Mode from sheet to test refresh, starter card, copy reply & user reuse
      await tester.tap(find.byKey(const Key('sheet_enter_demo_btn')));
      await tester.pumpAndSettle();

      // 2. Pull-to-refresh widget is present on Task Home
      expect(find.byKey(const Key('thread_list_refresh')), findsOneWidget);
      await controller.refreshThreads();
      await tester.pumpAndSettle();

      // 3. Create brand-new thread -> renders Empty Thread Starter card with tappable /plan chip
      await controller.createThread('/workspace/fresh-repo');
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('empty_thread_starter')), findsOneWidget);
      expect(find.byKey(const Key('starter_cmd_plan')), findsOneWidget);
      await tester.tap(find.byKey(const Key('starter_cmd_plan')));
      await tester.pumpAndSettle();
      final composer = tester.widget<TextField>(find.byKey(const Key('prompt_input_field')));
      expect(composer.controller!.text, equals('/plan '));

      // Send prompt -> starter card disappears; reply gets Copy Reply button; user bubble supports long-press reuse
      await tester.enterText(find.byKey(const Key('prompt_input_field')), 'Check auth tokens');
      await tester.tap(find.byKey(const Key('send_prompt_btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('empty_thread_starter')), findsNothing);

      final copyReplyFinder = find.byWidgetPredicate(
        (w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('copy_reply_'),
      );
      expect(copyReplyFinder, findsOneWidget);
      await tester.tap(copyReplyFinder);
      await tester.pumpAndSettle();
      expect(lastClipboard, contains('Check auth tokens'));

      final userBubbleFinder = find.byWidgetPredicate(
        (w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('user_bubble_'),
      );
      await tester.ensureVisible(userBubbleFinder.first);
      await tester.pumpAndSettle();
      await tester.longPress(userBubbleFinder.first);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('user_action_reuse')));
      await tester.pumpAndSettle();
      expect(composer.controller!.text, equals('Check auth tokens'));

      // Switch to Simplified Chinese at 360dp @ 1.4x -> zero overflow
      await prefs.setLocale(const Locale('zh', 'CN'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  test(
    'Batch B Flash review P1/P2/P3 regressions: backoff reset, resume safety, mid-sync drop, refresh concurrency, strict WS URL validation',
    () async {
      // P2-6 + P3-7: strict WebSocket URL validator & async updateHost future rejection
      expect(isValidWebSocketUrl('ws://192.168.1.10:8765/ws'), isTrue);
      expect(isValidWebSocketUrl('wss://relay.example.com/ws'), isTrue);
      expect(isValidWebSocketUrl('ws://[::1]:8765/ws'), isTrue);
      expect(isValidWebSocketUrl('ws://192.168.1.10:0/ws'), isFalse);
      expect(isValidWebSocketUrl('ws://192.168.1.10:/ws'), isFalse);
      expect(isValidWebSocketUrl('ws://192.168.1.10:99999/ws'), isFalse);
      expect(isValidWebSocketUrl('ws://user:pass@192.168.1.10:8765/ws'), isFalse);
      expect(isValidWebSocketUrl('ws://192.168.1.10:8765/ws#frag'), isFalse);
      expect(isValidWebSocketUrl('ws://192.168.1.10:8765/a b'), isFalse);

      final kv = InMemoryKeyValueStore();
      final hostStore = HostStore(kv);
      final dpk = toBase64Url(randomBytes(32));
      await hostStore.saveHost(HostProfile(
        daemonId: 'd_auto',
        daemonName: 'Auto Host',
        url: 'ws://192.168.1.10:8765/ws',
        daemonIdentityPub: dpk,
        addedAt: 1,
      ));
      // Must return a Future error rather than throwing synchronously
      Future<List<HostProfile>>? invalidFuture;
      expect(
        () {
          invalidFuture = hostStore.updateHost(
            daemonIdentityPub: dpk,
            daemonName: 'A' * 120,
            url: 'ws://user:pass@192.168.1.10:8765/ws',
          );
        },
        returnsNormally,
      );
      await expectLater(invalidFuture, throwsA(isA<HostStoreException>()));
      // Clamps overly long host names to 80 chars
      final updatedHosts = await hostStore.updateHost(
        daemonIdentityPub: dpk,
        daemonName: 'N' * 120,
        url: 'ws://192.168.1.10:8765/ws',
      );
      expect(updatedHosts.single.daemonName.length, equals(80));

      // P1-1 + P1-2 + P2-5: backoff reset after exhaustion, mid-sync drop arming,
      // non-recoverable INVALID_URL halt, MobileLifecycleManager resume guard,
      // and refreshThreads concurrency + deleted thread cleanup.
      var attempts = 0;
      var listCalls = 0;
      Object? nextFail;
      Future<List<ThreadSummary>> Function()? listHandler;
      _DropReconnectClient? latestClient;

      final controller = SessionController(
        hostStore: hostStore,
        autoReconnectDelays: const [Duration(milliseconds: 25)],
        clientFactory: (opts) {
          final c = _DropReconnectClient(
            opts,
            onConnectAttempt: () => attempts += 1,
            failWith: nextFail,
            onListThreads: () {
              listCalls += 1;
              return listHandler != null ? listHandler() : Future.value(const []);
            },
          );
          latestClient = c;
          return c;
        },
      );
      addTearDown(controller.dispose);
      await controller.initialize();

      // P1-2: mid-sync failure after connect() succeeded still arms auto-reconnect
      var failFirstList = true;
      listHandler = () async {
        if (failFirstList) {
          failFirstList = false;
          throw KiteonClientException('Socket closed mid-sync', code: 'DISCONNECTED');
        }
        return [
          const ThreadSummary(
            threadId: 'thr_live',
            cwd: '/workspace/app',
            title: 'Live thread',
            activeEngineId: 'agy',
            activeSegmentId: 'seg_1',
            status: 'idle',
            latestSeq: 0,
            createdAt: 1,
            updatedAt: 1,
          ),
        ];
      };
      expect(await controller.connectSavedHost(controller.savedHosts.single), isFalse);
      expect(controller.isAutoReconnecting, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(controller.isConnected, isTrue);
      expect(attempts, equals(2));

      // P2-5: concurrent refreshThreads deduplicated + deleted selected thread cleared
      await controller.selectThread('thr_live');
      expect(controller.selectedThreadId, equals('thr_live'));
      final gate = Completer<List<ThreadSummary>>();
      listCalls = 0;
      listHandler = () => gate.future;
      final r1 = controller.refreshThreads();
      final r2 = controller.refreshThreads();
      gate.complete(const []); // thr_live deleted on daemon
      await Future.wait([r1, r2]);
      expect(listCalls, equals(1));
      expect(controller.selectedThreadId, isNull);

      // P1-1: exhaust backoff (1 attempt), then manual reconnect resets attempt & re-arms backoff
      listHandler = null;
      nextFail = KiteonClientException('Transient timeout', code: 'CONNECT_TIMEOUT');
      latestClient!.simulateUnexpectedDrop();
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(controller.isAutoReconnecting, isFalse); // exhausted after 1 retry
      final attemptsAfterExhaust = attempts;

      // Manual reconnect fails transiently -> must re-arm attempt 1/1
      expect(await controller.reconnectAndSync(), isFalse);
      expect(controller.autoReconnectAttempt, equals(1));
      expect(controller.isAutoReconnecting, isTrue);
      nextFail = null;
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(controller.isConnected, isTrue);
      expect(attempts, greaterThan(attemptsAfterExhaust + 1));

      // P1-1 + lifecycle: explicit disconnect blocks resume auto-reconnect
      final blob = InMemoryBlobStore();
      final lifecycle = MobileLifecycleManager(
        sessionController: controller,
        localCache: LocalCache(blob),
        draftStore: DraftStore(blob),
        appLock: AppLockController(InMemoryKeyValueStore()),
        notifications: NotificationService(InMemoryNotificationBackend()),
      );
      await controller.disconnect();
      expect(controller.canResumeReconnect, isFalse);
      final beforeResumeAttempts = attempts;
      lifecycle.handleLifecycleState(AppLifecycleState.paused);
      lifecycle.handleLifecycleState(AppLifecycleState.resumed);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(attempts, equals(beforeResumeAttempts));

      // P1-2 + lifecycle: non-recoverable INVALID_URL halts auto-reconnect & resume reconnect
      nextFail = KiteonClientException('Bad URL', code: 'INVALID_URL');
      expect(await controller.connectSavedHost(controller.savedHosts.single), isFalse);
      expect(controller.isAutoReconnecting, isFalse);
      expect(controller.canResumeReconnect, isFalse);
      final afterInvalidUrlAttempts = attempts;
      lifecycle.handleLifecycleState(AppLifecycleState.paused);
      lifecycle.handleLifecycleState(AppLifecycleState.resumed);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(attempts, equals(afterInvalidUrlAttempts));
    },
  );

  testWidgets(
    'Batch B Flash review P2-4 & P3-10 regressions: non-empty unsynced thread does not flash starter, starter prepends & focuses composer, long command chip zero overflow',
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
        daemonId: 'd_auto',
        daemonName: 'Auto Host',
        url: 'ws://192.168.1.10:8765/ws',
        daemonIdentityPub: dpk,
        addedAt: 1,
      ));

      final subGate = Completer<SyncBatch>();
      const historyThread = ThreadSummary(
        threadId: 'thr_hist',
        cwd: '/workspace/hist',
        title: 'Existing history thread',
        activeEngineId: 'agy',
        activeSegmentId: 'seg_1',
        status: 'idle',
        latestSeq: 12,
        createdAt: 1,
        updatedAt: 2,
      );
      const freshThread = ThreadSummary(
        threadId: 'thr_fresh',
        cwd: '/workspace/fresh',
        title: 'Fresh thread',
        activeEngineId: 'agy',
        activeSegmentId: 'seg_1',
        status: 'idle',
        latestSeq: 1,
        createdAt: 3,
        updatedAt: 3,
      );

      final controller = SessionController(
        hostStore: hostStore,
        autoReconnectDelays: const [],
        clientFactory: (opts) => _DropReconnectClient(
          opts,
          onConnectAttempt: () {},
          onListThreads: () async => const [historyThread, freshThread],
          onSubscribeThread: (tid, afterSeq) {
            if (tid == 'thr_hist') return subGate.future;
            return Future.value(const SyncBatch(
              threadId: 'thr_fresh',
              thread: freshThread,
              segments: [],
              latestSeq: 1,
              pendingPermissions: [],
              config: SessionConfigSnapshot(
                availableCommands: [
                  SlashCommandInfo(
                    name: 'very_long_custom_acp_command_name_exceeding_narrow_viewport_width',
                    description: 'Stress test ellipsis',
                  ),
                ],
              ),
              events: [
                EventRecord(
                  seq: 1,
                  threadId: 'thr_fresh',
                  segmentId: 'seg_1',
                  ts: 1,
                  kind: 'session_boundary',
                  payload: {'engineId': 'agy', 'reason': 'initial'},
                ),
              ],
            ));
          },
        ),
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      expect(await controller.connectSavedHost(controller.savedHosts.single), isTrue);

      await tester.pumpWidget(KiteonApp(controller: controller));
      await tester.pumpAndSettle();

      // Open thr_hist while subscribeThread is still pending (timeline.lastSeq == 0 < latestSeq == 12)
      await tester.tap(find.byKey(const Key('thread_row_thr_hist')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byKey(const Key('empty_thread_starter')), findsNothing);

      // Complete subscription with 1 message -> still no starter
      subGate.complete(const SyncBatch(
        threadId: 'thr_hist',
        thread: historyThread,
        segments: [],
        latestSeq: 12,
        pendingPermissions: [],
        config: SessionConfigSnapshot(),
        events: [
          EventRecord(
            seq: 12,
            threadId: 'thr_hist',
            segmentId: 'seg_1',
            ts: 2,
            kind: 'user_message',
            payload: {'text': 'Existing prompt'},
          ),
        ],
      ));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('empty_thread_starter')), findsNothing);

      // Switch to synced empty thread with long slash command -> starter renders with zero overflow,
      // preserves existing composer text by prepending command, and focuses composer.
      await tester.tap(find.byKey(const Key('back_to_threads_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('thread_row_thr_fresh')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('empty_thread_starter')), findsOneWidget);

      await tester.enterText(find.byKey(const Key('prompt_input_field')), 'fix login');
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      await tester.tap(
        find.byKey(const Key('starter_cmd_very_long_custom_acp_command_name_exceeding_narrow_viewport_width')),
      );
      await tester.pumpAndSettle();
      final composer = tester.widget<TextField>(find.byKey(const Key('prompt_input_field')));
      expect(
        composer.controller!.text,
        equals('/very_long_custom_acp_command_name_exceeding_narrow_viewport_width fix login'),
      );
      expect(composer.focusNode?.hasFocus, isTrue);
      expect(tester.takeException(), isNull);
    },
  );
}
