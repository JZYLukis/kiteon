import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/app_lock.dart';
import 'package:kiteon_mobile/core/error_format.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/notify/notification_service.dart';
import 'package:kiteon_mobile/state/draft_store.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/send_queue_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/ui/conversation_pane.dart';
import 'package:kiteon_mobile/ui/conversation_search.dart';
import 'package:kiteon_mobile/ui/diff_viewer_page.dart';
import 'package:kiteon_mobile/ui/image_annotator_page.dart';
import 'package:kiteon_mobile/ui/kiteon_app.dart';
import 'package:kiteon_mobile/ui/markdown_view.dart';
import 'package:kiteon_mobile/ui/qr_scan_page.dart';
import 'package:kiteon_mobile/ui/settings_page.dart';

// 1x1 transparent PNG bytes for attachment testing.
final Uint8List _kTinyPngBytes = Uint8List.fromList(const [
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
  0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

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

class _RecordingOrderSecureStore implements SecureKeyValueStore {
  final Map<String, String> data = {};
  final List<String> ops = [];
  bool failDelete = false;

  @override
  Future<String?> read(String key) async => data[key];

  @override
  Future<void> write(String key, String value) async {
    ops.add('secure:write:$key');
    data[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    ops.add('secure:delete:$key');
    if (failDelete) throw StateError('Keystore delete failed');
    data.remove(key);
  }
}

class _RecordingOrderHintStore implements LocalBlobStore {
  final Map<String, String> data = {};
  final List<String> ops;

  _RecordingOrderHintStore(this.ops);

  @override
  Future<String?> read(String name) async => data[name];

  @override
  Future<void> write(String name, String value) async {
    ops.add('hint:write:$name');
    data[name] = value;
  }

  @override
  Future<void> delete(String name) async {
    ops.add('hint:delete:$name');
    data.remove(name);
  }

  @override
  Future<void> sweepTempFiles({Duration minAge = const Duration(hours: 1)}) async {}
}

class _DelayedConnectFakeClient extends KiteonClient {
  _DelayedConnectFakeClient(super.options, this.connectGate);

  final Completer<ServerReadyInfo> connectGate;
  bool disposed = false;

  @override
  Future<ServerReadyInfo> connect() => connectGate.future;

  @override
  Future<void> dispose() async {
    disposed = true;
    await super.dispose();
  }
}

void main() {
  test('Round 1 #26: ReDoS guard blocks chained ? and double unbounded quantifiers while allowing normal regex', () {
    expect(isPotentiallyUnsafeRegex('${'a?' * 30}${'a' * 30}'), isTrue);
    expect(isPotentiallyUnsafeRegex('.*.*!'), isTrue);
    expect(isPotentiallyUnsafeRegex('(a+)+b'), isTrue);
    expect(isPotentiallyUnsafeRegex('colou?r'), isFalse);
    expect(isPotentiallyUnsafeRegex('error.*timeout'), isFalse);
    expect(isPotentiallyUnsafeRegex('foo|bar'), isFalse);
  });

  test('Round 1 #29: Markdown link pre-pass stays linear on adversarial brackets', () {
    final sw = Stopwatch()..start();
    final evil = '${'[' * 5000}](not-a-local-path)';
    final out = encodeMarkdownLocalLinks(evil);
    sw.stop();
    expect(out, equals(evil));
    expect(sw.elapsedMilliseconds, lessThan(250));
  });

  test('Round 1 #31: Calibrated Light & Dark theme tokens meet WCAG AA (>= 4.5:1) contrast', () {
    final light = AppThemeSpec.light.colors;
    final dark = AppThemeSpec.dark.colors;

    expect(_contrastRatio(light.idleTask, light.card), greaterThanOrEqualTo(4.5));
    expect(_contrastRatio(light.idleTask, light.background), greaterThanOrEqualTo(4.5));
    expect(_contrastRatio(light.diffAdded, light.card), greaterThanOrEqualTo(4.5));
    expect(_contrastRatio(light.diffRemoved, light.card), greaterThanOrEqualTo(4.5));

    expect(_contrastRatio(dark.foregroundSubtlest, dark.card), greaterThanOrEqualTo(4.5));
    expect(_contrastRatio(dark.destructive, dark.card), greaterThanOrEqualTo(4.5));
    expect(_contrastRatio(dark.onBrand, dark.destructive), greaterThanOrEqualTo(4.5));
    expect(_contrastRatio(dark.idleTask, dark.card), greaterThanOrEqualTo(4.5));
  });

  test('Round 1 #34: DISCONNECTED, session AEAD KiteonCryptoException, and pending tool status map cleanly', () {
    const en = KiteonStrings(false);
    const zh = KiteonStrings(true);

    expect(formatUserFriendlyError('KiteonClientException(DISCONNECTED: socket closed)', en), en.notConnectedError);
    expect(formatUserFriendlyError('KiteonCryptoException: Frame counter mismatch', en), en.errEncryptedSessionFailed);
    expect(formatUserFriendlyError('KiteonCryptoException: Frame counter mismatch', zh), zh.errEncryptedSessionFailed);
    expect(formatUserFriendlyError('KiteonCryptoException: Invalid pairing URI syntax', en), en.errInvalidPairingUri);
    expect(en.localizeToolStatus('pending'), 'Pending');
    expect(zh.localizeToolStatus('pending'), '等待中');
  });

  test('Round 1 #21: AppLockController deletes hint BEFORE secure key, restores hint on delete failure, and uses monotonic timers',
      () async {
    final secure = _RecordingOrderSecureStore();
    final hint = _RecordingOrderHintStore(secure.ops);
    var wall = DateTime(2026, 11, 27, 12, 0, 0);
    var mono = Duration.zero;

    final lock = AppLockController(
      secure,
      hintStore: hint,
      clock: () => wall,
      monotonicClock: () => mono,
      backgroundRelockGrace: const Duration(seconds: 30),
      onScreenSecurityChanged: (_) {},
    );
    await lock.load();
    expect(await lock.enablePin('1234'), isTrue);

    // 5 failed attempts trigger 30s monotonic cooldown
    for (var i = 0; i < 4; i++) {
      expect(lock.verifyAndUnlock('9999'), PinUnlockStatus.invalidPin);
    }
    expect(lock.verifyAndUnlock('9999'), PinUnlockStatus.cooldownActive);
    await lock.pendingPersist;
    expect(lock.isInCooldown, isTrue);

    // Roll wall clock forward +1 hour -> monotonic clock did NOT advance, so cooldown stays active!
    wall = wall.add(const Duration(hours: 1));
    expect(lock.isInCooldown, isTrue);

    // Advance monotonic clock past 30s -> cooldown clears
    mono += const Duration(seconds: 31);
    expect(lock.isInCooldown, isFalse);
    expect(lock.verifyAndUnlock('1234'), PinUnlockStatus.unlocked);

    // Background relock uses monotonic clock (immune to wall-clock jump backward)
    lock.onAppBackgrounded();
    wall = wall.subtract(const Duration(hours: 2));
    mono += const Duration(seconds: 35);
    lock.onAppResumed();
    expect(lock.isLocked, isTrue);
    expect(lock.verifyAndUnlock('1234'), PinUnlockStatus.unlocked);

    // Failed secureStore.delete in disablePin restores hint so fail-closed stays intact
    secure.ops.clear();
    secure.failDelete = true;
    expect(await lock.disablePin('1234'), isFalse);
    expect(hint.data.values.contains('1'), isTrue);

    // Successful disablePin deletes hint BEFORE secure record
    secure.ops.clear();
    secure.failDelete = false;
    expect(await lock.disablePin('1234'), isTrue);
    final hintDelIdx = secure.ops.indexWhere((o) => o.startsWith('hint:delete:'));
    final secDelIdx = secure.ops.indexWhere((o) => o.startsWith('secure:delete:'));
    expect(hintDelIdx, greaterThanOrEqualTo(0));
    expect(secDelIdx, greaterThan(hintDelIdx));
  });

  test('Round 1 #16, #18, #19, #23: Multi-item Demo queue drains all items, unsubscribed threads do not drain, and removeSavedHost during Demo connect aborts cleanly',
      () async {
    final hostStore = HostStore(InMemoryKeyValueStore());
    final queueStore = SendQueueStore(InMemoryBlobStore());
    await queueStore.load();

    final delayedGate = Completer<ServerReadyInfo>();
    final spawned = <_DelayedConnectFakeClient>[];

    final controller = SessionController(
      hostStore: hostStore,
      sendQueueStore: queueStore,
      clientFactory: (opts) {
        final c = _DelayedConnectFakeClient(opts, delayedGate);
        spawned.add(c);
        return c;
      },
    );
    await controller.initialize();
    await controller.enterDemoMode();

    // Pick first idle thread in Demo mode and queue 3 prompts -> all 3 must drain!
    final idleThread = controller.threads.firstWhere((t) => t.status == 'idle');
    await controller.selectThread(idleThread.threadId);
    final initialCount = controller.activeTimeline!.entries.length;
    await queueStore.enqueue(hostKey: 'demo', threadId: idleThread.threadId, text: 'Batch item 1');
    await queueStore.enqueue(hostKey: 'demo', threadId: idleThread.threadId, text: 'Batch item 2');
    await queueStore.enqueue(hostKey: 'demo', threadId: idleThread.threadId, text: 'Batch item 3');
    await controller.triggerQueueDrain(idleThread.threadId);
    for (var i = 0; i < 10; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(queueStore.itemsFor('demo', idleThread.threadId), isEmpty);
    final afterEntries = controller.activeTimeline!.entries;
    final userTexts = afterEntries
        .where((e) => e.kind == TimelineEntryKind.userMessage)
        .map((e) => e.text)
        .toList();
    expect(afterEntries.length, greaterThan(initialCount));
    expect(userTexts, containsAllInOrder(['Batch item 1', 'Batch item 2', 'Batch item 3']));

    // #18: Unsubscribing a thread prevents background draining into it
    final otherThread = controller.threads.firstWhere((t) => t.threadId != idleThread.threadId);
    await controller.selectThread(otherThread.threadId);
    await queueStore.enqueue(hostKey: 'demo', threadId: idleThread.threadId, text: 'Should stay queued');
    await controller.triggerQueueDrain(idleThread.threadId);
    expect(queueStore.itemsFor('demo', idleThread.threadId).length, equals(1));

    // #23: DemoKiteonClient clears stale pendingPermissions on sendPrompt completion
    final waitingThread = controller.threads.firstWhere(
      (t) => t.status == 'waiting_permission',
      orElse: () => otherThread,
    );
    await controller.selectThread(waitingThread.threadId);
    await controller.sendPrompt('Proceed directly');
    await Future<void>.delayed(Duration.zero);
    // Re-subscribe to confirm server-side DemoKiteonClient._pendingPermissions was also cleared
    await controller.selectThread(otherThread.threadId);
    await controller.selectThread(waitingThread.threadId);
    expect(controller.activeTimeline!.pendingPermissions, isEmpty);

    // #19: Removing a host while connecting from Demo Mode aborts connect without resurrecting host or leaving Demo Mode
    final dpk = toBase64Url(randomBytes(32));
    final saved = HostProfile(
      daemonId: 'd_del',
      daemonName: 'Doomed Host',
      url: 'ws://127.0.0.1:9999/ws',
      daemonIdentityPub: dpk,
      addedAt: 1,
    );
    await hostStore.saveHost(saved);
    final connectFut = controller.connectSavedHost(saved);
    await Future<void>.delayed(Duration.zero);
    await controller.removeSavedHost(dpk);
    delayedGate.complete(const ServerReadyInfo(daemonId: 'd_del', daemonName: 'Doomed Host', paired: true));
    expect(await connectFut, isFalse);
    expect(controller.isDemoMode, isTrue);
    expect(controller.savedHosts.any((h) => h.daemonIdentityPub == dpk), isFalse);
    expect(spawned.every((c) => c.disposed), isTrue);

    controller.dispose();
  });

  testWidgets('Round 1 #25 & #22: Android Back does NOT pop hidden routes behind AppLockGate', (tester) async {
    final secureKv = InMemoryKeyValueStore();
    final appLock = AppLockController(secureKv, onScreenSecurityChanged: (_) {});
    await appLock.load();
    await appLock.enablePin('1234');
    final notifBackend = InMemoryNotificationBackend();
    final notifications = NotificationService(notifBackend);

    final ctrl = SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
    await tester.pumpWidget(
      KiteonApp(
        controller: ctrl,
        appLock: appLock,
        notifications: notifications,
      ),
    );
    await tester.pumpAndSettle();
    // Cold launch starts locked because PIN is configured; unlock first.
    expect(find.byKey(const Key('app_lock_screen')), findsOneWidget);
    await tester.enterText(find.byKey(const Key('app_lock_pin_field')), '1234');
    await tester.tap(find.byKey(const Key('app_lock_unlock_btn')));
    await tester.pumpAndSettle();

    await ctrl.enterDemoMode();
    await tester.pumpAndSettle();

    // Open SettingsPage on root Navigator
    await tester.tap(find.byKey(const Key('settings_btn')));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPage), findsOneWidget);

    // Lock app while SettingsPage is pushed
    appLock.lockNow();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('app_lock_screen')), findsOneWidget);

    // Simulate Android system Back button press while locked!
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    // Unlock -> SettingsPage MUST still be on top (not popped while locked!)
    await tester.enterText(find.byKey(const Key('app_lock_pin_field')), '1234');
    await tester.tap(find.byKey(const Key('app_lock_unlock_btn')));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPage), findsOneWidget);

    ctrl.dispose();
    appLock.dispose();
  });

  testWidgets('Round 1 #27 & #28: 600dp rotation preserves pending attachments; tight 360x320 keyboard + PermissionBanner + QueueStrip has zero overflow',
      (tester) async {
    final hostStore = HostStore(InMemoryKeyValueStore());
    final queueStore = SendQueueStore(InMemoryBlobStore());
    final draftStore = DraftStore(InMemoryBlobStore());
    await queueStore.load();
    await draftStore.load();

    final ctrl = SessionController(
      hostStore: hostStore,
      sendQueueStore: queueStore,
      draftStore: draftStore,
    );
    await ctrl.initialize();
    await ctrl.enterDemoMode();
    final waitThread = ctrl.threads.firstWhere((t) => t.status == 'waiting_permission');
    await ctrl.selectThread(waitThread.threadId);
    await queueStore.enqueue(hostKey: 'demo', threadId: waitThread.threadId, text: 'Queued prompt 1');
    await queueStore.enqueue(hostKey: 'demo', threadId: waitThread.threadId, text: 'Queued prompt 2');

    // #28: Tight 360x320 pane (simulating 360x640 phone with IME keyboard + AppBar) with BOTH PermissionBanner and QueueStrip
    final promptCtrl = TextEditingController();
    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: Scaffold(
          body: SizedBox(
            width: 360,
            height: 320,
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
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('send_queue_strip')), findsOneWidget);
    promptCtrl.dispose();

    // #27: Rotate across 600dp breakpoint inside KiteonApp while holding a pending attachment
    tester.view.physicalSize = const Size(420, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      KiteonApp(
        controller: ctrl,
        draftStore: draftStore,
        onPickImage: () async => PickedImageData(
          bytes: _kTinyPngBytes,
          mimeType: 'image/png',
          fileName: 'shot.png',
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('composer_add_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('attach_image_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('pending_attachment_0')), findsOneWidget);

    // Expand width across 600dp into wide dual-pane -> attachment MUST survive!
    tester.view.physicalSize = const Size(900, 800);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('wide_dual_pane_shell')), findsOneWidget);
    expect(find.byKey(const Key('pending_attachment_0')), findsOneWidget);

    ctrl.dispose();
  });

  testWidgets('Round 1 #32 & #35: Corrupt Image.memory bytes fallback, 1500-line virtualized DiffViewerPage, and native QR scanner MethodChannel fallback',
      (tester) async {
    // Corrupt bytes in ImageAnnotatorPage -> renders cleanly without uncaught exception
    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: ImageAnnotatorPage(
          imageBytes: Uint8List.fromList(const [0, 1, 2, 3, 4, 5]),
          strings: const KiteonStrings(false),
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(const Key('annotator_canvas')), findsOneWidget);

    // 1500-line DiffViewerPage expands lazily via ListView.builder
    final oldText = List.generate(750, (i) => 'const a$i = $i;').join('\n');
    final newText = List.generate(750, (i) => 'const b$i = ${i + 1};').join('\n');
    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: DiffViewerPage(
          diffs: [DiffContent(path: 'src/large.dart', oldText: oldText, newText: newText)],
          strings: const KiteonStrings(false),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('diff_file_header_src/large.dart')), findsOneWidget);

    // Native dev.kiteon/qr_scanner MethodChannel unavailable -> shows clean fallback UI
    const qrChannel = MethodChannel('dev.kiteon/qr_scanner');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      qrChannel,
      (call) async => throw PlatformException(code: 'CAMERA_UNAVAILABLE'),
    );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(qrChannel, null);
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: const QrScanPage(strings: KiteonStrings(false)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(const KiteonStrings(false).qrCameraUnavailable), findsOneWidget);
    expect(find.byKey(const Key('qr_paste_fallback_btn')), findsOneWidget);
  });

  testWidgets('Round 1 #27b & #29b: Sending prompt clears DraftStore and streaming Markdown preserves closing code fence',
      (tester) async {
    final draftStore = DraftStore(InMemoryBlobStore());
    await draftStore.load();

    final ctrl = SessionController(
      hostStore: HostStore(InMemoryKeyValueStore()),
      draftStore: draftStore,
    );
    await ctrl.initialize();
    await ctrl.enterDemoMode();
    final tid = ctrl.threads.firstWhere((t) => t.status == 'idle').threadId;
    await ctrl.selectThread(tid);
    draftStore.setDraft('demo', tid, 'unsent draft');
    expect(draftStore.draftFor('demo', tid), 'unsent draft');

    final promptCtrl = TextEditingController(text: 'unsent draft');
    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: Scaffold(
          body: ConversationPane(
            controller: ctrl,
            promptController: promptCtrl,
            strings: const KiteonStrings(false),
            showBackButton: false,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('send_prompt_btn')));
    await tester.pumpAndSettle();
    expect(draftStore.draftFor('demo', tid), isEmpty);

    // #29b: Streaming closing fence renders valid code block with copy button
    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: const Scaffold(
          body: KiteonMarkdownView(
            data: '```dart\nfinal x = 1;\n```',
            strings: KiteonStrings(false),
            streaming: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('final x = 1;'), findsOneWidget);
    expect(find.byKey(const ValueKey('code_block_copy_btn')), findsOneWidget);

    promptCtrl.dispose();
    ctrl.dispose();
  });
}
