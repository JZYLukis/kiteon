import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/app_lock.dart';
import 'package:kiteon_mobile/core/code_highlight.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/state/draft_store.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/send_queue_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/state/ui_prefs.dart';
import 'package:kiteon_mobile/ui/host_switcher_sheet.dart';
import 'package:kiteon_mobile/ui/inline_diff_preview.dart';
import 'package:kiteon_mobile/ui/markdown_view.dart';
import 'package:kiteon_mobile/ui/settings_page.dart';

// 1x1 transparent PNG
const String _kTinyPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';

class _TestHostClient extends KiteonClient {
  _TestHostClient(super.options, {required this.daemonId, required this.daemonName});

  final String daemonId;
  final String daemonName;
  final _events = StreamController<EventRecord>.broadcast();
  final _sync = StreamController<SyncBatch>.broadcast();
  final _upd = StreamController<ThreadSummary>.broadcast();
  final _st = StreamController<KiteonConnectionState>.broadcast();
  bool _connected = false;

  @override
  Stream<EventRecord> get events => _events.stream;
  @override
  Stream<SyncBatch> get syncBatches => _sync.stream;
  @override
  Stream<ThreadSummary> get threadUpdates => _upd.stream;
  @override
  Stream<KiteonConnectionState> get connectionStates => _st.stream;
  @override
  bool get isConnected => _connected;

  @override
  Future<ServerReadyInfo> connect() async {
    _connected = true;
    _st.add(KiteonConnectionState.connected);
    return ServerReadyInfo(daemonId: daemonId, daemonName: daemonName, paired: true);
  }

  @override
  Future<List<ThreadSummary>> listThreads() async => const [
        ThreadSummary(
          threadId: 'thr_1',
          title: 'Active Task',
          cwd: '/repo',
          activeSegmentId: 'seg_1',
          activeEngineId: 'agy',
          status: 'idle',
          latestSeq: 1,
          createdAt: 100,
          updatedAt: 100,
        ),
      ];

  @override
  Future<SyncBatch> subscribeThread(String threadId, {int afterSeq = 0, String? syncEpoch}) async {
    const thread = ThreadSummary(
      threadId: 'thr_1',
      title: 'Active Task',
      cwd: '/repo',
      activeSegmentId: 'seg_1',
      activeEngineId: 'agy',
      status: 'idle',
      latestSeq: 1,
      createdAt: 100,
      updatedAt: 100,
    );
    return const SyncBatch(
      threadId: 'thr_1',
      thread: thread,
      segments: [],
      events: [],
      latestSeq: 1,
      pendingPermissions: [],
      config: SessionConfigSnapshot(currentModeId: 'default'),
    );
  }

  @override
  Future<void> disconnect() async {
    _connected = false;
    await _events.close();
    await _sync.close();
    await _upd.close();
    await _st.close();
  }
}

Widget _wrap(Widget child) {
  return MaterialApp(
    theme: KiteonTheme.light(),
    home: Scaffold(body: SingleChildScrollView(child: child)),
  );
}

void main() {
  group('P0-04: Markdown image fetch safety (single-tap + opt-in HTTPS auto-load)', () {
    testWidgets(
        'remote https image does not auto-fetch by default and loads on single tap without confirmation dialog',
        (tester) async {
      await tester.pumpWidget(
        _wrap(
          const KiteonMarkdownView(
            data: '![Tracker](https://tracker.example/pixel.png)',
            strings: KiteonStrings(false),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Never auto-create NetworkImage when auto-load is off (default)
      final imagesBefore = tester.widgetList<Image>(find.byType(Image)).toList();
      expect(imagesBefore.any((img) => img.image is NetworkImage), isFalse);
      expect(find.byKey(const Key('remote_image_placeholder_card')), findsOneWidget);
      expect(find.textContaining('tracker.example'), findsOneWidget);
      expect(find.byKey(const Key('load_external_image_btn')), findsOneWidget);

      // Single tap loads directly in place with zero AlertDialog modal friction
      await tester.tap(find.byKey(const Key('load_external_image_btn')));
      await tester.pump();
      expect(find.byType(AlertDialog), findsNothing);
      expect(
        tester.widgetList<Image>(find.byType(Image)).any((img) => img.image is NetworkImage),
        isTrue,
      );
    });

    testWidgets(
        'opt-in autoLoadRemoteImages auto-loads https only while keeping cleartext http and local paths guarded',
        (tester) async {
      await tester.pumpWidget(
        _wrap(
          const KiteonMarkdownView(
            data: '![Secure](https://cdn.example/diagram.png)\n\n'
                '![Plain](http://plain.example/insecure.png)\n\n'
                '![Local](file:///etc/passwd)',
            strings: KiteonStrings(false),
            autoLoadRemoteImages: true,
          ),
        ),
      );
      await tester.pump();

      final networkUrls = tester
          .widgetList<Image>(find.byType(Image))
          .map((img) => img.image)
          .whereType<NetworkImage>()
          .map((n) => n.url)
          .toList();
      expect(networkUrls, contains('https://cdn.example/diagram.png'));
      expect(networkUrls, isNot(contains('http://plain.example/insecure.png')));
      expect(
        tester.widgetList<Image>(find.byType(Image)).any((img) => img.image is FileImage),
        isFalse,
      );
      expect(find.byKey(const Key('remote_image_placeholder_card')), findsOneWidget);
      expect(find.textContaining('http://plain.example'), findsOneWidget);
      expect(find.byKey(const Key('blocked_image_placeholder_card')), findsOneWidget);

      // Explicit single tap on cleartext placeholder still loads on demand
      await tester.tap(find.byKey(const Key('remote_image_placeholder_card')));
      await tester.pump();
      final networkUrlsAfterTap = tester
          .widgetList<Image>(find.byType(Image))
          .map((img) => img.image)
          .whereType<NetworkImage>()
          .map((n) => n.url)
          .toList();
      expect(networkUrlsAfterTap, contains('http://plain.example/insecure.png'));
    });

    testWidgets(
        'UiPrefsController persists autoLoadRemoteImages and SettingsPage + KiteonUiPrefsScope update Markdown reactively',
        (tester) async {
      final store = InMemoryBlobStore();
      final prefs = UiPrefsController(store);
      final appLock = AppLockController(InMemoryKeyValueStore());
      expect(prefs.autoLoadRemoteImages, isFalse);

      await tester.pumpWidget(
        MaterialApp(
          theme: KiteonTheme.light(),
          home: KiteonUiPrefsScope(
            notifier: prefs,
            child: const Scaffold(
              body: KiteonMarkdownView(
                data: '![Arch](https://docs.example/arch.png)',
                strings: KiteonStrings(false),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(
        tester.widgetList<Image>(find.byType(Image)).any((img) => img.image is NetworkImage),
        isFalse,
      );

      // Flip the Settings switch and verify persistence + reactive Markdown update
      await tester.pumpWidget(
        MaterialApp(
          theme: KiteonTheme.light(),
          home: SettingsPage(
            prefs: prefs,
            appLock: appLock,
            onOpenUsage: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      final toggleFinder =
          find.byKey(const Key('settings_auto_load_remote_images_switch'));
      await tester.ensureVisible(toggleFinder);
      await tester.pumpAndSettle();
      await tester.tap(toggleFinder);
      await tester.pumpAndSettle();
      expect(prefs.autoLoadRemoteImages, isTrue);

      final reloaded = UiPrefsController(store);
      await reloaded.load();
      expect(reloaded.autoLoadRemoteImages, isTrue);

      await tester.pumpWidget(
        MaterialApp(
          theme: KiteonTheme.light(),
          home: KiteonUiPrefsScope(
            notifier: prefs,
            child: const Scaffold(
              body: KiteonMarkdownView(
                data: '![Arch](https://docs.example/arch.png)',
                strings: KiteonStrings(false),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(
        tester.widgetList<Image>(find.byType(Image)).any((img) => img.image is NetworkImage),
        isTrue,
      );

      // Turning preference back off returns unconfirmed remote images to placeholder
      await prefs.setAutoLoadRemoteImages(false);
      await tester.pump();
      expect(
        tester.widgetList<Image>(find.byType(Image)).any((img) => img.image is NetworkImage),
        isFalse,
      );
      expect(find.byKey(const Key('remote_image_placeholder_card')), findsOneWidget);

      reloaded.dispose();
      prefs.dispose();
      appLock.dispose();
    });

    testWidgets('file:, local paths, traversal, and unknown schemes never instantiate FileImage',
        (tester) async {
      await tester.pumpWidget(
        _wrap(
          const KiteonMarkdownView(
            data: '![a](file:///etc/passwd)\n\n'
                '![b](/tmp/secret.png)\n\n'
                '![c](javascript:alert(1))\n\n'
                '![d](assets/../secret.png)\n\n'
                '![e](resource:///etc/passwd)',
            strings: KiteonStrings(false),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final allImages = tester.widgetList<Image>(find.byType(Image)).toList();
      expect(allImages.any((img) => img.image is FileImage), isFalse);
      expect(allImages.any((img) => img.image is NetworkImage), isFalse);
      expect(allImages.any((img) => img.image is AssetImage), isFalse);
      expect(find.byKey(const Key('blocked_image_placeholder_card')), findsNWidgets(5));
    });

    testWidgets('small valid data:image/png renders MemoryImage while oversized or SVG data URI is blocked',
        (tester) async {
      // Valid 1x1 PNG
      await tester.pumpWidget(
        _wrap(
          const KiteonMarkdownView(
            data: '![ok](data:image/png;base64,$_kTinyPngBase64)',
            strings: KiteonStrings(false),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester.widgetList<Image>(find.byType(Image)).any((img) => img.image is MemoryImage),
        isTrue,
      );

      // Oversized (> 512 KiB) data URI is safely blocked without decoding
      final oversizedPayload = base64Encode(Uint8List(520 * 1024));
      await tester.pumpWidget(
        _wrap(
          KiteonMarkdownView(
            data: '![big](data:image/png;base64,$oversizedPayload)',
            strings: const KiteonStrings(false),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester.widgetList<Image>(find.byType(Image)).any((img) => img.image is MemoryImage),
        isFalse,
      );
      expect(
        find.byKey(const Key('blocked_image_placeholder_card')).evaluate().isNotEmpty ||
            find.byType(SelectableText).evaluate().isNotEmpty,
        isTrue,
      );

      // Empty data URI renders blocked placeholder card without MemoryImage
      await tester.pumpWidget(
        _wrap(
          const KiteonMarkdownView(
            data: '![empty](data:image/png;base64,)',
            strings: KiteonStrings(false),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester.widgetList<Image>(find.byType(Image)).any((img) => img.image is MemoryImage),
        isFalse,
      );
      expect(find.byKey(const Key('blocked_image_placeholder_card')), findsOneWidget);

      // SVG data URI blocked
      final svgPayload = base64Encode(utf8.encode('<svg xmlns="http://www.w3.org/2000/svg"/>'));
      await tester.pumpWidget(
        _wrap(
          KiteonMarkdownView(
            data: '![svg](data:image/svg+xml;base64,$svgPayload)',
            strings: const KiteonStrings(false),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester.widgetList<Image>(find.byType(Image)).any((img) => img.image is MemoryImage),
        isFalse,
      );
      expect(find.byKey(const Key('blocked_image_placeholder_card')), findsOneWidget);
    });
  });

  group('P1-21: AppLockController deep-sleep / Doze relock', () {
    test('relocks on wall-clock deep sleep or backward jump while keeping short grace unlocked',
        () async {
      final kv = InMemoryKeyValueStore();
      var wall = DateTime(2026, 12, 4, 12, 0, 0);
      var mono = Duration.zero;

      final lock = AppLockController(
        kv,
        clock: () => wall,
        monotonicClock: () => mono,
        backgroundRelockGrace: const Duration(seconds: 30),
        onScreenSecurityChanged: (_) {},
      );
      await lock.load();
      expect(await lock.enablePin('1234'), isTrue);
      expect(lock.isLocked, isFalse);

      // (c) Both advance 10s (< 30s) -> stays unlocked
      lock.onAppBackgrounded();
      mono += const Duration(seconds: 10);
      wall = wall.add(const Duration(seconds: 10));
      lock.onAppResumed();
      expect(lock.isLocked, isFalse);

      // (a) Monotonic freezes at +2s during OS deep sleep while wall advances 35s -> relocks!
      lock.onAppBackgrounded();
      mono += const Duration(seconds: 2);
      wall = wall.add(const Duration(seconds: 35));
      lock.onAppResumed();
      expect(lock.isLocked, isTrue);
      expect(lock.verifyAndUnlock('1234'), PinUnlockStatus.unlocked);

      // (b) Wall clock jumps backwards while monotonic advances only 2s -> relocks!
      lock.onAppBackgrounded();
      mono += const Duration(seconds: 2);
      wall = wall.subtract(const Duration(minutes: 5));
      lock.onAppResumed();
      expect(lock.isLocked, isTrue);
      expect(lock.verifyAndUnlock('1234'), PinUnlockStatus.unlocked);

      // Cooldown remains enforced against both forward wall jump and backward wall jump
      for (var i = 0; i < 4; i++) {
        expect(lock.verifyAndUnlock('9999'), PinUnlockStatus.invalidPin);
      }
      expect(lock.verifyAndUnlock('9999'), PinUnlockStatus.cooldownActive);
      wall = wall.add(const Duration(hours: 1));
      expect(lock.isInCooldown, isTrue);
      mono += const Duration(seconds: 31);
      expect(lock.isInCooldown, isFalse);

      lock.dispose();
    });
  });

  group('P1-24: Pathological code & Markdown O(N) safety', () {
    test('highlightCode and highlightCodeLines bail out cleanly well under 500ms on delimiter floods',
        () {
      debugClearHighlightCache();
      final sw1 = Stopwatch()..start();
      final spans = highlightCode('(' * 20000, 'js', brightness: Brightness.light);
      sw1.stop();
      expect(spans, isNull);
      expect(sw1.elapsedMilliseconds, lessThan(500));

      final sw2 = Stopwatch()..start();
      final lineSpans = highlightCodeLines('[\n' * 500, 'dart', brightness: Brightness.dark);
      sw2.stop();
      expect(lineSpans, isNull);
      expect(sw2.elapsedMilliseconds, lessThan(500));
    });

    testWidgets('KiteonMarkdownView renders 40000 unmatched "[" in well under 500ms',
        (tester) async {
      final sw = Stopwatch()..start();
      await tester.pumpWidget(
        _wrap(
          KiteonMarkdownView(
            data: '[' * 40000,
            strings: const KiteonStrings(false),
          ),
        ),
      );
      await tester.pump();
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(500));
      expect(find.byType(SelectableText), findsOneWidget);
    });

    testWidgets('InlineDiffPreview renders collapsed 24-line preview without stalling on large diffs',
        (tester) async {
      final oldLines = List.generate(150, (i) => 'final v$i = $i;').join('\n');
      final newLines = List.generate(150, (i) => 'final v$i = ${i + 1};').join('\n');
      final sw = Stopwatch()..start();
      await tester.pumpWidget(
        _wrap(
          InlineDiffPreview(
            diffs: [DiffContent(path: 'lib/large.dart', oldText: oldLines, newText: newLines)],
            strings: const KiteonStrings(false),
          ),
        ),
      );
      await tester.pump();
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(500));
      expect(find.byKey(const Key('inline_diff_expand_all')), findsOneWidget);

      await tester.tap(find.byKey(const Key('inline_diff_expand_all')));
      await tester.pump();
      expect(find.byKey(const Key('inline_diff_expand_all')), findsNothing);
    });
  });

  group('P1-25: Host removal confirmation dialog', () {
    testWidgets('cancel preserves host, draft, and queue; confirm deletes them', (tester) async {
      final kv = InMemoryKeyValueStore();
      final blob = InMemoryBlobStore();
      final hostStore = HostStore(kv);
      final draftStore = DraftStore(blob);
      final queueStore = SendQueueStore(blob);
      await draftStore.load();
      await queueStore.load();

      final controller = SessionController(
        hostStore: hostStore,
        draftStore: draftStore,
        sendQueueStore: queueStore,
        clientFactory: (opts) => _TestHostClient(
          opts,
          daemonId: 'daemon_1',
          daemonName: 'Desktop Alpha',
        ),
      );
      await controller.initialize();

      final dpk = toBase64Url(randomBytes(32));
      final uri = buildPairingUri(PairingUriData(
        version: kiteonProtocolVersion,
        url: 'ws://127.0.0.1:8765/ws',
        daemonIdentityPub: dpk,
        pairingToken: toBase64Url(randomBytes(32)),
        daemonName: 'Desktop Alpha',
      ));
      expect(await controller.pairAndConnect(uri), isTrue);

      draftStore.setDraft(dpk, 'thr_1', 'Unsent draft text');
      await queueStore.enqueue(hostKey: dpk, threadId: 'thr_1', text: 'Queued message');

      await tester.pumpWidget(
        MaterialApp(
          theme: KiteonTheme.light(),
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                key: const Key('open_sheet'),
                onPressed: () => showHostSwitcherSheet(
                  context: ctx,
                  controller: controller,
                  strings: const KiteonStrings(false),
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.byKey(const Key('open_sheet')));
      await tester.pumpAndSettle();

      // Tap remove -> dialog opens -> cancel keeps host, draft, and queue intact
      await tester.tap(find.byKey(const Key('remove_host_btn_daemon_1')));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.byKey(const Key('confirm_remove_host_btn')), findsOneWidget);

      await tester.tap(find.byKey(const Key('cancel_remove_host_btn')));
      await tester.pumpAndSettle();
      expect(controller.savedHosts.length, equals(1));
      expect(draftStore.draftFor(dpk, 'thr_1'), equals('Unsent draft text'));
      expect(queueStore.itemsFor(dpk, 'thr_1').length, equals(1));

      // Tap remove again -> confirm deletes host, draft, and queue
      await tester.tap(find.byKey(const Key('remove_host_btn_daemon_1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('confirm_remove_host_btn')));
      await tester.pumpAndSettle();

      expect(controller.savedHosts, isEmpty);
      expect(draftStore.draftFor(dpk, 'thr_1'), isEmpty);
      expect(queueStore.itemsFor(dpk, 'thr_1'), isEmpty);

      controller.dispose();
    });
  });

  test('EN/ZH l10n parity for P0-04 and P1-25 strings', () {
    const en = KiteonStrings(false);
    const zh = KiteonStrings(true);
    expect(en.removeHostConfirmTitle, isNotEmpty);
    expect(zh.removeHostConfirmTitle, isNot(equals(en.removeHostConfirmTitle)));
    expect(en.removeHostConfirmBody('Host A', isActive: true), contains('Host A'));
    expect(zh.removeHostConfirmBody('Host A', isActive: true), contains('Host A'));
    expect(en.removeHostConfirmBody('Host A', isActive: false), contains('Host A'));
    expect(zh.removeHostConfirmBody('Host A', isActive: false), contains('Host A'));
    expect(en.removeHostAction, isNot(equals(zh.removeHostAction)));
    expect(en.loadExternalImage, isNot(equals(zh.loadExternalImage)));
    expect(en.remoteImageLoadFailed, isNot(equals(zh.remoteImageLoadFailed)));
    expect(en.autoLoadRemoteImagesSettingLabel,
        isNot(equals(zh.autoLoadRemoteImagesSettingLabel)));
    expect(en.autoLoadRemoteImagesSettingSubtitle, contains('HTTPS'));
    expect(zh.autoLoadRemoteImagesSettingSubtitle, contains('HTTPS'));
    expect(en.blockedImageLabel, isNot(equals(zh.blockedImageLabel)));
  });
}
