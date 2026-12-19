import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/app_lock.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/demo/demo_client.dart';
import 'package:kiteon_mobile/notify/notification_service.dart';
import 'package:kiteon_mobile/state/draft_store.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/lifecycle_manager.dart';
import 'package:kiteon_mobile/state/local_cache.dart';
import 'package:kiteon_mobile/state/send_queue_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/state/ui_prefs.dart';
import 'package:kiteon_mobile/ui/conversation_pane.dart';
import 'package:kiteon_mobile/ui/image_annotator_page.dart';
import 'package:kiteon_mobile/ui/kiteon_app.dart';

// Valid 1x1 transparent PNG bytes
final Uint8List _kValidPngBytes = Uint8List.fromList(
  base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
  ),
);

void main() {
  test(
      'DirectoryBlobStore writes atomically, prevents path traversal, and sweeps orphaned .tmp files',
      () async {
    final tmpDir = await Directory.systemTemp.createTemp('kiteon_blob_test_');
    try {
      final store = DirectoryBlobStore(directoryProvider: () async => tmpDir);
      final orphanTmp =
          File('${tmpDir.path}${Platform.pathSeparator}stale.123.tmp');
      await orphanTmp.writeAsString('partial');
      expect(await orphanTmp.exists(), isTrue);

      // Default 30s minAge protects fresh in-flight temp files; minAge: Duration.zero sweeps immediately
      await store.sweepTempFiles();
      expect(await orphanTmp.exists(), isTrue);
      await store.sweepTempFiles(minAge: Duration.zero);
      expect(await orphanTmp.exists(), isFalse);

      // Hostile key with traversal characters must still stay strictly inside tmpDir
      const hostileKey = '../../etc/passwd?host=1';
      await store.write(hostileKey, '{"ok":true}');
      expect(await store.read(hostileKey), equals('{"ok":true}'));
      final files = tmpDir.listSync().whereType<File>().toList();
      expect(files.length, equals(1));
      expect(files.single.parent.path, equals(tmpDir.path));

      await store.delete(hostileKey);
      expect(await store.read(hostileKey), isNull);
    } finally {
      await tmpDir.delete(recursive: true);
    }
  });

  test(
      'LocalCache SWR sanitizes running/waiting statuses offline and replaces preview on live sync',
      () async {
    final blob = InMemoryBlobStore();
    final cache = LocalCache(blob, debounce: Duration.zero);
    await cache.init();

    const host = HostProfile(
      daemonId: 'd_swr',
      daemonName: 'Workstation',
      url: 'ws://127.0.0.1:47821/ws',
      daemonIdentityPub: 'pub_swr_1',
      addedAt: 100,
    );

    final tl = ThreadTimelineState(threadId: 'demo_thr_auth');
    tl.applyEvent(const EventRecord(
      seq: 1,
      ts: 1,
      threadId: 'demo_thr_auth',
      segmentId: 'seg_1',
      kind: 'user_message',
      payload: {'text': 'Cached user prompt'},
    ));
    tl.applyEvent(const EventRecord(
      seq: 2,
      ts: 2,
      threadId: 'demo_thr_auth',
      segmentId: 'seg_1',
      kind: 'tool_call',
      payload: {
        'toolCallId': 'tc_sub_cached',
        'name': 'Agent',
        'kind': 'subagent',
        'title': 'Explore: Cached subagent',
        'status': 'in_progress',
        'subagent': {
          'id': 'sub_cached_1',
          'status': 'in_progress',
          'steps': [
            {
              'id': 'st1',
              'kind': 'tool',
              'title': 'Read a.dart',
              'status': 'in_progress'
            },
          ],
        },
      },
    ));
    await cache.saveNow(
      hostKey: host.daemonIdentityPub,
      threads: const [
        ThreadSummary(
          threadId: 'demo_thr_auth',
          title: 'Cached approval thread',
          cwd: '/workspace/app',
          activeSegmentId: 'seg_1',
          activeEngineId: 'agy',
          status: 'waiting_permission',
          latestSeq: 5,
          createdAt: 1,
          updatedAt: 2,
        ),
      ],
      timelines: {'demo_thr_auth': tl},
    );

    // Cold start into a fresh SessionController WITHOUT connecting yet -> instant SWR paint!
    final kv = InMemoryKeyValueStore();
    final hostStore = HostStore(kv);
    await hostStore.saveHost(host);

    final recordedAfterSeqs = <int>[];
    final controller = SessionController(
      hostStore: hostStore,
      localCache: cache,
      clientFactory: (opts) =>
          _TrackingDemoClient(opts, onSubscribeAfterSeq: recordedAfterSeqs.add),
    );
    await controller.initialize(autoConnect: false);

    expect(controller.isConnected, isFalse);
    expect(controller.threads.length, equals(1));
    // Sanitized offline status: never shows stale waiting_permission before live sync!
    expect(controller.threads.first.status, equals('idle'));
    await controller.selectThread('demo_thr_auth');
    expect(controller.activeTimeline?.isCachedPreview, isTrue);
    expect(controller.activeTimeline?.entries.first.text,
        equals('Cached user prompt'));
    // Audit P1-4 regression: offline cached tool/subagent/step statuses must not stay stuck in_progress
    final cachedSub = controller.activeTimeline!.entries[1];
    expect(cachedSub.status, isNull);
    expect(cachedSub.subagent?.status, isNull);
    expect(cachedSub.subagent?.steps.single.status, isNull);

    // Connecting live replaces cached preview authoritatively using afterSeq: 0
    final ok = await controller.connectSavedHost(host);
    expect(ok, isTrue);
    expect(recordedAfterSeqs.first, equals(0));
    expect(controller.activeTimeline?.isCachedPreview, isFalse);
    expect(controller.activeTimeline?.pendingPermissions, isNotEmpty);

    controller.dispose();
    cache.dispose();
  });

  test(
      'AppLockController salted iterated PIN lock enforces 5-attempt 30s cooldown and resume re-lock',
      () async {
    var now = DateTime(2026, 11, 27, 10, 0, 0);
    final kv = InMemoryKeyValueStore();
    final lock = AppLockController(
      kv,
      clock: () => now,
      backgroundRelockGrace: const Duration(seconds: 30),
    );
    await lock.load();
    expect(lock.isEnabled, isFalse);
    expect(lock.isLocked, isFalse);

    // Invalid format rejected
    expect(await lock.enablePin('12a'), isFalse);
    expect(await lock.enablePin('123'), isFalse);
    expect(await lock.enablePin('246810'), isTrue);
    expect(lock.isEnabled, isTrue);
    expect(lock.isLocked, isFalse);

    // Cold reload starts locked
    final reloaded = AppLockController(kv, clock: () => now);
    await reloaded.load();
    expect(reloaded.isEnabled, isTrue);
    expect(reloaded.isLocked, isTrue);

    // 4 wrong attempts -> invalidPin; 5th -> 30s cooldown (persisted across restart — P1-3!)
    for (var i = 0; i < 4; i++) {
      expect(reloaded.verifyAndUnlock('000000'),
          equals(PinUnlockStatus.invalidPin));
    }
    expect(reloaded.verifyAndUnlock('000000'),
        equals(PinUnlockStatus.cooldownActive));
    expect(reloaded.isInCooldown, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 10));

    // P1-3 regression: cold restart with same SecureKeyValueStore preserves cooldown!
    final restarted = AppLockController(kv, clock: () => now);
    await restarted.load();
    expect(restarted.isInCooldown, isTrue);
    expect(restarted.verifyAndUnlock('246810'),
        equals(PinUnlockStatus.cooldownActive));
    restarted.dispose();

    // Even correct PIN is rejected during cooldown
    expect(reloaded.verifyAndUnlock('246810'),
        equals(PinUnlockStatus.cooldownActive));

    // Advance 31 seconds -> cooldown lifted -> correct PIN unlocks
    now = now.add(const Duration(seconds: 31));
    expect(reloaded.isInCooldown, isFalse);
    expect(
        reloaded.verifyAndUnlock('246810'), equals(PinUnlockStatus.unlocked));
    expect(reloaded.isLocked, isFalse);

    // Short background (<30s) does not relock; >=30s relocks on resume
    reloaded.onAppBackgrounded();
    now = now.add(const Duration(seconds: 10));
    reloaded.onAppResumed();
    expect(reloaded.isLocked, isFalse);

    reloaded.onAppBackgrounded();
    now = now.add(const Duration(seconds: 35));
    reloaded.onAppResumed();
    expect(reloaded.isLocked, isTrue);

    expect(await reloaded.changePin('246810', '9988'), isTrue);
    expect(await reloaded.disablePin('9988'), isTrue);
    expect(reloaded.isEnabled, isFalse);

    lock.dispose();
    reloaded.dispose();
  });

  test(
      'MobileLifecycleManager grace-window background disconnect, reconnect, and foreground notification suppression',
      () async {
    final blob = InMemoryBlobStore();
    final cache = LocalCache(blob);
    final drafts = DraftStore(blob);
    final notifBackend = InMemoryNotificationBackend();
    final notifications = NotificationService(notifBackend);
    final kv = InMemoryKeyValueStore();
    final hostStore = HostStore(kv);
    final appLock = AppLockController(kv);
    const host = HostProfile(
      daemonId: 'd_life',
      daemonName: 'Dev Host',
      url: 'ws://127.0.0.1:47821/ws',
      daemonIdentityPub: 'pub_life_1',
      addedAt: 1,
    );
    await hostStore.saveHost(host);

    var connectCount = 0;
    final controller = SessionController(
      hostStore: hostStore,
      localCache: cache,
      draftStore: drafts,
      notificationService: notifications,
      clientFactory: (opts) {
        connectCount += 1;
        return DemoKiteonClient(opts);
      },
    );
    await notifications.initialize(
      onSelectTarget: (target) => controller.selectThread(target.threadId),
    );
    await controller.initialize(autoConnect: true);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(controller.isConnected, isTrue);
    expect(connectCount, equals(1));
    await controller.selectThread('demo_thr_ui');

    final lifecycle = MobileLifecycleManager(
      sessionController: controller,
      localCache: cache,
      draftStore: drafts,
      appLock: appLock,
      notifications: notifications,
      backgroundDisconnectGrace: const Duration(milliseconds: 40),
    )..attach();

    // Foreground suppresses notifications
    await notifications.notifyPermissionRequired(
      threadId: 'demo_thr_auth',
      requestId: 'req_fg',
      threadTitle: 'Auth',
      permissionTitle: 'Edit pkce.ts',
      hostKey: 'pub_life_1',
    );
    expect(notifBackend.sent, isEmpty);

    // Backgrounding enables deduped notifications and triggers grace disconnect
    lifecycle.handleLifecycleState(AppLifecycleState.paused);
    await notifications.notifyPermissionRequired(
      threadId: 'demo_thr_auth',
      requestId: 'req_bg_1',
      threadTitle: 'Auth',
      permissionTitle: 'Edit pkce.ts',
      hostKey: 'pub_life_1',
    );
    await notifications.notifyPermissionRequired(
      threadId: 'demo_thr_auth',
      requestId: 'req_bg_1', // duplicate requestId suppressed
      threadTitle: 'Auth',
      permissionTitle: 'Edit pkce.ts',
      hostKey: 'pub_life_1',
    );
    expect(notifBackend.sent.length, equals(1));

    // Wait past grace window -> disconnected cleanly while preserving selectedThreadId & activeHost!
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(controller.isConnected, isFalse);
    expect(controller.selectedThreadId, equals('demo_thr_ui'));
    expect(controller.activeHost?.daemonIdentityPub, equals('pub_life_1'));

    // Resuming foreground triggers reconnectAndSync automatically
    lifecycle.handleLifecycleState(AppLifecycleState.resumed);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(controller.isConnected, isTrue);
    expect(connectCount, equals(2));

    // Tapping notification switches selected thread (host-scoped payload decoded cleanly)
    notifBackend.simulateTap(
      const NotificationTarget(threadId: 'demo_thr_auth', hostKey: 'pub_life_1')
          .encode(),
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(controller.selectedThreadId, equals('demo_thr_auth'));

    // P1-13 regression: backgrounding BEFORE connect finishes still schedules disconnect once connected!
    await controller.disconnectForBackground();
    expect(controller.isConnected, isFalse);
    lifecycle.handleLifecycleState(AppLifecycleState.paused);
    expect(lifecycle.hasPendingBackgroundDisconnect, isFalse);
    await controller.reconnectAndSync();
    expect(controller.isConnected, isTrue);
    expect(lifecycle.hasPendingBackgroundDisconnect, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(controller.isConnected, isFalse);

    lifecycle.detach();
    controller.dispose();
    cache.dispose();
    drafts.dispose();
    appLock.dispose();
  });

  testWidgets(
      'Per-thread drafts, offline SendQueue + QueueStrip edit & auto-drain, and image attachment + annotation',
      (tester) async {
    expect(detectAllowedImageMime(_kValidPngBytes), equals('image/png'));
    expect(detectAllowedImageMime(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0])),
        equals('image/jpeg'));
    expect(
        detectAllowedImageMime(Uint8List.fromList(utf8.encode('<svg></svg>'))),
        isNull);

    final blob = InMemoryBlobStore();
    final drafts = DraftStore(blob, debounce: Duration.zero);
    final queue = SendQueueStore(blob);
    final prefs = UiPrefsController(blob);
    final kv = InMemoryKeyValueStore();
    final hostStore = HostStore(kv);
    const host = HostProfile(
      daemonId: 'd_q',
      daemonName: 'Queue Host',
      url: 'ws://127.0.0.1:47821/ws',
      daemonIdentityPub: 'pub_queue_1',
      addedAt: 1,
    );
    await hostStore.saveHost(host);

    late DemoKiteonClient liveClient;
    final controller = SessionController(
      hostStore: hostStore,
      draftStore: drafts,
      sendQueueStore: queue,
      isAutoDrainEnabled: () => prefs.autoDrainQueue,
      autoReconnectDelays: const [],
      clientFactory: (opts) {
        liveClient = DemoKiteonClient(opts);
        return liveClient;
      },
    );

    tester.view.physicalSize = const Size(1000, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(
      KiteonApp(
        controller: controller,
        uiPrefs: prefs,
        draftStore: drafts,
        autoConnectOnStart: true,
        onPickImage: () async => PickedImageData(
          bytes: _kValidPngBytes,
          mimeType: 'image/png',
          fileName: 'ui_bug.png',
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 1. Per-thread drafts survive switching threads back and forth
    await tester.tap(find.byKey(const Key('thread_row_demo_thr_ui')));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.byKey(const Key('prompt_input_field')), 'Draft for UI thread');
    await tester.pump();

    await tester.tap(find.byKey(const Key('thread_row_demo_thr_docs')));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('prompt_input_field')))
          .controller!
          .text,
      isEmpty,
    );
    await tester.enterText(
        find.byKey(const Key('prompt_input_field')), 'Draft for Docs thread');
    await tester.pump();

    await tester.tap(find.byKey(const Key('thread_row_demo_thr_ui')));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('prompt_input_field')))
          .controller!
          .text,
      equals('Draft for UI thread'),
    );

    // 2. Attach image via '+' Add sheet -> open ImageAnnotatorPage -> draw stroke & undo/done -> send with attachment
    await tester.tap(find.byKey(const Key('composer_add_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('attach_image_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('pending_attachment_0')), findsOneWidget);

    await tester.tap(find.byKey(const Key('pending_attachment_0')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('annotator_canvas')), findsOneWidget);
    await tester.tap(find.byKey(const Key('annotator_tool_arrow')));
    await tester.pump();
    await tester.drag(
        find.byKey(const Key('annotator_canvas')), const Offset(40, 30));
    await tester.pump();
    await tester.tap(find.byKey(const Key('annotator_undo_btn')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('annotator_done_btn')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('send_prompt_btn')));
    await tester.pumpAndSettle();
    expect(find.textContaining('ui_bug.png'), findsWidgets);
    expect(drafts.draftFor(host.daemonIdentityPub, 'demo_thr_ui'), isEmpty);

    // 3. Offline queueing on demo_thr_docs -> QueueStrip displays item -> Edit pulls back -> re-queue -> reconnect auto-drains!
    await tester.tap(find.byKey(const Key('thread_row_demo_thr_docs')));
    await tester.pumpAndSettle();
    await liveClient.disconnect();
    await tester.pumpAndSettle();
    expect(controller.isConnected, isFalse);

    await tester.enterText(
        find.byKey(const Key('prompt_input_field')), 'Queued offline fix');
    await tester.tap(find.byKey(const Key('queue_prompt_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('send_queue_strip')), findsOneWidget);
    expect(find.text('Queued offline fix'), findsOneWidget);

    final queuedId =
        queue.itemsFor(host.daemonIdentityPub, 'demo_thr_docs').first.id;
    await tester.tap(find.byKey(Key('queue_edit_$queuedId')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('send_queue_strip')), findsNothing);
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('prompt_input_field')))
          .controller!
          .text,
      equals('Queued offline fix'),
    );

    // Re-queue and reconnect -> auto-drains automatically!
    await tester.tap(find.byKey(const Key('queue_prompt_btn')));
    await tester.pumpAndSettle();
    expect(queue.itemsFor(host.daemonIdentityPub, 'demo_thr_docs').length,
        equals(1));

    await controller.reconnectAndSync();
    await tester.pumpAndSettle();
    expect(queue.itemsFor(host.daemonIdentityPub, 'demo_thr_docs'), isEmpty);
    expect(find.textContaining('Demo reply for: "Queued offline fix"'),
        findsOneWidget);

    controller.dispose();
    drafts.dispose();
    queue.dispose();
    prefs.dispose();
  });

  testWidgets(
      'SettingsPage configures conversation display, appearance, PIN lock, and Licenses',
      (tester) async {
    final blob = InMemoryBlobStore();
    final prefs = UiPrefsController(blob);
    final kv = InMemoryKeyValueStore();
    final appLock = AppLockController(kv);
    final controller = SessionController(hostStore: HostStore(kv));

    tester.view.physicalSize = const Size(412, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(
      KiteonApp(
        controller: controller,
        uiPrefs: prefs,
        appLock: appLock,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('enter_demo_btn')));
    await tester.pumpAndSettle();

    // Open Settings
    await tester.tap(find.byKey(const Key('settings_btn')));
    await tester.pumpAndSettle();
    expect(find.text('Settings'), findsOneWidget);

    // Toggle code highlighting off
    await tester.tap(find.byKey(const Key('settings_code_highlight_switch')));
    await tester.pumpAndSettle();
    expect(prefs.codeHighlightEnabled, isFalse);

    await tester.tap(find.byKey(const Key('settings_follow_streaming_switch')));
    await tester.pumpAndSettle();
    expect(prefs.followStreamingOutput, isFalse);

    await tester.scrollUntilVisible(
        find.byKey(const Key('settings_tool_details_dropdown')), 100);
    await tester.tap(find.byKey(const Key('settings_tool_details_dropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Expand All').last);
    await tester.pumpAndSettle();
    expect(prefs.toolDetailsDisplayMode, ToolDetailsDisplayMode.expanded);

    await tester.scrollUntilVisible(
        find.byKey(const Key('settings_group_tools_switch')), 100);
    await tester.tap(find.byKey(const Key('settings_group_tools_switch')));
    await tester.pumpAndSettle();
    expect(prefs.groupConsecutiveTools, isFalse);

    final reloadedPrefs = UiPrefsController(blob);
    await reloadedPrefs.load();
    expect(reloadedPrefs.followStreamingOutput, isFalse);
    expect(
        reloadedPrefs.toolDetailsDisplayMode, ToolDetailsDisplayMode.expanded);
    expect(reloadedPrefs.groupConsecutiveTools, isFalse);
    reloadedPrefs.dispose();

    await prefs.setLocale(const Locale('zh', 'CN'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('对话与流式输出'), -100);
    expect(find.text('对话与流式输出'), findsOneWidget);
    expect(find.text('工具详情默认显示'), findsOneWidget);
    tester.view.physicalSize = const Size(360, 740);
    tester.platformDispatcher.textScaleFactorTestValue = 1.4;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
        find.byKey(const Key('settings_group_tools_switch')), 100);
    expect(tester.takeException(), isNull);
    tester.platformDispatcher.textScaleFactorTestValue = 1.0;
    tester.view.physicalSize = const Size(412, 860);
    await prefs.setLocale(const Locale('en'));
    await tester.pumpAndSettle();

    // Enable PIN lock (1357) and Lock Now -> AppLockGate blocks access until unlocked
    await tester.scrollUntilVisible(
        find.byKey(const Key('settings_enable_pin_btn')), 150);
    await tester
        .ensureVisible(find.byKey(const Key('settings_enable_pin_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings_enable_pin_btn')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('pin_new_field')), '1357');
    await tester.enterText(find.byKey(const Key('pin_confirm_field')), '1357');
    await tester.tap(find.byKey(const Key('pin_save_btn')));
    await tester.pumpAndSettle();
    expect(appLock.isEnabled, isTrue);

    await tester.tap(find.byKey(const Key('settings_lock_now_btn')));
    await tester.pumpAndSettle();
    // P0-1 regression: AppLockGate in MaterialApp.builder covers pushed SettingsPage route!
    expect(find.byKey(const Key('app_lock_screen')), findsOneWidget);
    expect(
        find.byKey(const Key('settings_code_highlight_switch')), findsNothing);

    // Wrong PIN shows error; right PIN unlocks directly back to SettingsPage
    await tester.enterText(find.byKey(const Key('app_lock_pin_field')), '9999');
    await tester.tap(find.byKey(const Key('app_lock_unlock_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('app_lock_screen')), findsOneWidget);
    expect(find.text('Incorrect PIN'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('app_lock_pin_field')), '1357');
    await tester.tap(find.byKey(const Key('app_lock_unlock_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('app_lock_screen')), findsNothing);
    expect(find.byKey(const Key('settings_disable_pin_btn')), findsOneWidget);

    // P1-4 regression: Disable PIN dialog closes cleanly without disposing controller during pop animation
    await tester.tap(find.byKey(const Key('settings_disable_pin_btn')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('disable_pin_field')), '1357');
    await tester.tap(find.byKey(const Key('confirm_disable_pin_btn')));
    await tester.pumpAndSettle();
    expect(appLock.isEnabled, isFalse);
    expect(tester.takeException(), isNull);

    // Open-Source Licenses page opens cleanly
    await tester.scrollUntilVisible(
        find.byKey(const Key('settings_licenses_tile')), 150);
    await tester.ensureVisible(find.byKey(const Key('settings_licenses_tile')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings_licenses_tile')));
    await tester.pumpAndSettle();
    expect(find.text('Kiteon'), findsWidgets);

    controller.dispose();
    prefs.dispose();
    appLock.dispose();
  });

  testWidgets(
      'P0-1/P0-2/P1-8/P2-14/P2-15 regressions: lock covers DiffViewerPage, keychain throw boots cleanly, demo purge, 360dp ZH running composer no overflow',
      (tester) async {
    // P0-2: Keychain read error in AppLockController.load() must NOT hang KiteonApp on spinner
    final throwingStore = _ThrowingKeyValueStore();
    final resilientLock = AppLockController(throwingStore);
    final bootCtrl =
        SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
    await tester
        .pumpWidget(KiteonApp(controller: bootCtrl, appLock: resilientLock));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('enter_demo_btn')), findsOneWidget);
    bootCtrl.dispose();
    resilientLock.dispose();

    // P0-1 & P2-15: Lock covers pushed DiffViewerPage and defers notification tap until unlocked
    final blob = InMemoryBlobStore();
    final drafts = DraftStore(blob, debounce: Duration.zero);
    final queue = SendQueueStore(blob);
    final kv = InMemoryKeyValueStore();
    final appLock = AppLockController(kv);
    await appLock.enablePin('4321');
    final notifBackend = InMemoryNotificationBackend();
    final notifications = NotificationService(notifBackend);
    final controller = SessionController(
      hostStore: HostStore(kv),
      draftStore: drafts,
      sendQueueStore: queue,
      notificationService: notifications,
    );

    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(
            size: Size(360, 740), textScaler: TextScaler.linear(1.4)),
        child: KiteonApp(
          controller: controller,
          initialLocale: const Locale('zh', 'CN'),
          appLock: appLock,
          draftStore: drafts,
          notifications: notifications,
        ),
      ),
    );
    await tester.pumpAndSettle();
    // Cold launch starts locked -> unlock
    expect(find.byKey(const Key('app_lock_screen')), findsOneWidget);
    await tester.enterText(find.byKey(const Key('app_lock_pin_field')), '4321');
    await tester.tap(find.byKey(const Key('app_lock_unlock_btn')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('enter_demo_btn')));
    await tester.pumpAndSettle();

    // Open demo_thr_auth (waiting_permission -> isRunning == true) on 360dp @ 1.4x ZH -> zero overflow!
    await tester.tap(find.byKey(const Key('thread_row_demo_thr_auth')));
    await tester.pumpAndSettle();
    // Empty draft while running shows circular Stop only; typing reveals Stop + Queue side-by-side
    expect(find.byKey(const Key('cancel_turn_btn')), findsOneWidget);
    expect(tester.takeException(), isNull);

    // P1-8: Draft + queued item created in Demo Mode are purged on exitDemoMode()
    await tester.enterText(
        find.byKey(const Key('prompt_input_field')), 'Ephemeral demo draft');
    await tester.pump();
    expect(find.byKey(const Key('queue_prompt_btn')), findsOneWidget);
    expect(find.byKey(const Key('cancel_turn_btn')), findsOneWidget);
    expect(drafts.draftFor('demo', 'demo_thr_auth'),
        equals('Ephemeral demo draft'));

    // Open DiffViewerPage -> lockNow() MUST occlude DiffViewerPage completely!
    await tester.tap(find.byKey(const Key('open_thread_diffs_btn')));
    await tester.pumpAndSettle();
    expect(find.textContaining('变更对比'), findsOneWidget);

    appLock.lockNow();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('app_lock_screen')), findsOneWidget);
    expect(find.textContaining('变更对比'), findsNothing);

    // Cross-phase audit: Android Back while locked MUST be consumed and NOT pop DiffViewerPage underneath
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('app_lock_screen')), findsOneWidget);
    expect(find.textContaining('变更对比'), findsNothing);

    // Notification tap while locked is deferred until unlock
    notifBackend.simulateTap(
      const NotificationTarget(threadId: 'demo_thr_docs', hostKey: 'demo')
          .encode(),
    );
    await tester.pump();
    expect(controller.selectedThreadId, equals('demo_thr_auth'));

    // Unlock restores navigation and applies deferred notification tap
    await tester.enterText(find.byKey(const Key('app_lock_pin_field')), '4321');
    await tester.tap(find.byKey(const Key('app_lock_unlock_btn')));
    await tester.pumpAndSettle();
    expect(controller.selectedThreadId, equals('demo_thr_docs'));

    await controller.exitDemoMode();
    expect(drafts.draftFor('demo', 'demo_thr_auth'), isEmpty);
    expect(queue.itemsFor('demo', 'demo_thr_auth'), isEmpty);

    controller.dispose();
    drafts.dispose();
    queue.dispose();
    appLock.dispose();
  });

  test(
      'P1-6 regression: _maybeDrainQueue requeues prompt on TURN_IN_PROGRESS without data loss',
      () async {
    final blob = InMemoryBlobStore();
    final queue = SendQueueStore(blob);
    final kv = InMemoryKeyValueStore();
    final hostStore = HostStore(kv);
    const host = HostProfile(
      daemonId: 'd_busy',
      daemonName: 'Busy Host',
      url: 'ws://127.0.0.1:47821/ws',
      daemonIdentityPub: 'pub_busy_1',
      addedAt: 1,
    );
    await hostStore.saveHost(host);

    final controller = SessionController(
      hostStore: hostStore,
      sendQueueStore: queue,
      clientFactory: (opts) => _TurnInProgressDemoClient(opts),
    );
    await controller.initialize(autoConnect: true);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await controller.selectThread('demo_thr_docs');
    await controller.enqueuePrompt('Must not be lost on TURN_IN_PROGRESS');
    expect(queue.itemsFor(host.daemonIdentityPub, 'demo_thr_docs').length,
        equals(1));

    await controller.triggerQueueDrain('demo_thr_docs');
    // Prompt was rejected pre-execution with TURN_IN_PROGRESS -> still safely at front of queue!
    expect(queue.itemsFor(host.daemonIdentityPub, 'demo_thr_docs').length,
        equals(1));
    expect(
      queue.itemsFor(host.daemonIdentityPub, 'demo_thr_docs').first.text,
      equals('Must not be lost on TURN_IN_PROGRESS'),
    );

    controller.dispose();
    queue.dispose();
  });

  test(
      'AnnotationStroke appends normalized [0..1] pen paths vs 2-point arrow/rect bounds cleanly',
      () {
    const pen = AnnotationStroke(
      tool: AnnotationTool.pen,
      color: Colors.red,
      strokeWidth: 3,
      points: [Offset(0.1, 0.2)],
    );
    final pen2 = pen
        .appendPoint(const Offset(0.5, 0.5))
        .appendPoint(const Offset(1.5, -0.2));
    expect(pen2.points.length, equals(3));
    expect(pen2.points.last, equals(const Offset(1.0, 0.0)));

    const rect = AnnotationStroke(
      tool: AnnotationTool.rect,
      color: Colors.blue,
      strokeWidth: 3,
      points: [Offset(0.2, 0.3)],
    );
    final rect2 = rect
        .appendPoint(const Offset(0.5, 0.5))
        .appendPoint(const Offset(0.8, 0.9));
    expect(
        rect2.points, equals([const Offset(0.2, 0.3), const Offset(0.8, 0.9)]));

    // Verify KiteonStrings localization parity for Batch 3 strings
    const zh = KiteonStrings(true);
    const en = KiteonStrings(false);
    expect(zh.settingsTitle, isNot(equals(en.settingsTitle)));
    expect(zh.annotatorTitle, isNot(equals(en.annotatorTitle)));
    expect(zh.pinCooldownText(12), contains('12'));
    expect(en.pinCooldownText(12), contains('12'));
    expect(KiteonTheme.light().brightness, equals(Brightness.light));
  });

  test(
      'Cross-phase audit: AppLock fail-closed on unreadable configured lock, rollback on write failure, cooldown clamp, NotificationService pre-init enable, and removeSavedHost cancels in-flight connect',
      () async {
    // 1. Fail-closed when hintStore confirms PIN was previously configured and secure store throws
    final hintBlob = InMemoryBlobStore();
    final secureFlags = <bool>[];
    final goodKv = InMemoryKeyValueStore();
    var now = DateTime(2026, 11, 27, 12, 0, 0);
    final setupLock = AppLockController(
      goodKv,
      hintStore: hintBlob,
      clock: () => now,
      onScreenSecurityChanged: secureFlags.add,
    );
    expect(await setupLock.enablePin('2580'), isTrue);
    expect(secureFlags.last, isTrue);

    final failClosedLock = AppLockController(
      _ThrowingKeyValueStore(),
      hintStore: hintBlob,
      clock: () => now,
      onScreenSecurityChanged: secureFlags.add,
    );
    await failClosedLock.load();
    expect(failClosedLock.isEnabled, isTrue);
    expect(failClosedLock.isLocked, isTrue);
    expect(failClosedLock.hasLoadError, isTrue);
    expect(failClosedLock.shouldObscureContent, isTrue);
    failClosedLock.dispose();

    // 2. enablePin rolls back if secure storage write throws
    final writeFailLock = AppLockController(
      _WriteFailingKeyValueStore(),
      hintStore: InMemoryBlobStore(),
      clock: () => now,
      onScreenSecurityChanged: (_) {},
    );
    expect(await writeFailLock.enablePin('1357'), isFalse);
    expect(writeFailLock.isEnabled, isFalse);
    writeFailLock.dispose();

    // 3. Backward clock skew cannot extend loaded cooldown beyond 30s
    final farFutureKv = InMemoryKeyValueStore();
    await farFutureKv.write(
      'kiteon_app_lock_v1',
      jsonEncode({
        'v': 1,
        'rounds': 1000,
        'salt': toBase64Url(Uint8List(16)),
        'digest': toBase64Url(Uint8List(32)),
        'failedAttempts': 0,
        'cooldownUntilMs':
            now.add(const Duration(days: 30)).millisecondsSinceEpoch,
      }),
    );
    final clampedLock = AppLockController(farFutureKv,
        clock: () => now, onScreenSecurityChanged: (_) {});
    await clampedLock.load();
    expect(clampedLock.remainingCooldown.inSeconds, lessThanOrEqualTo(30));
    clampedLock.dispose();

    // 4. AppLock inactive privacy veil toggles shouldObscureContent without locking short pauses
    setupLock.onAppInactive();
    expect(setupLock.shouldObscureContent, isTrue);
    expect(setupLock.isLocked, isFalse);
    setupLock.onAppResumed();
    expect(setupLock.shouldObscureContent, isFalse);
    setupLock.dispose();

    // 5. NotificationService.setEnabled(true) before initialize() still prompts for OS permission once initialized
    final notifBackend = InMemoryNotificationBackend();
    final notifService = NotificationService(notifBackend);
    notifService.setEnabled(true);
    expect(notifBackend.permissionRequests, equals(0));
    await notifService.initialize(onSelectTarget: (_) {});
    expect(notifBackend.permissionRequests, equals(1));

    // 6. SessionController.removeSavedHost cancels in-flight connection and does NOT resurrect removed host
    final kv = InMemoryKeyValueStore();
    final hostStore = HostStore(kv);
    const host = HostProfile(
      daemonId: 'd_race',
      daemonName: 'Race Host',
      url: 'ws://127.0.0.1:47821/ws',
      daemonIdentityPub: 'pub_race_1',
      addedAt: 1,
    );
    await hostStore.saveHost(host);
    final slowController = SessionController(
      hostStore: hostStore,
      clientFactory: (opts) => _SlowConnectDemoClient(opts),
    );
    await slowController.initialize(autoConnect: false);
    final connectFuture = slowController.connectSavedHost(host);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await slowController.removeSavedHost(host.daemonIdentityPub);
    final connectOk = await connectFuture;
    expect(connectOk, isFalse);
    expect(slowController.isConnected, isFalse);
    expect(slowController.activeHost, isNull);
    expect(slowController.savedHosts, isEmpty);
    slowController.dispose();
  });

  testWidgets(
      'Cross-phase audit: ImageAnnotatorPage 360dp @ 1.4x EN/ZH has zero overflow & AppLockGate shows privacy shield and retry state',
      (tester) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    for (final isZh in [false, true]) {
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
              size: Size(360, 740), textScaler: TextScaler.linear(1.4)),
          child: MaterialApp(
            theme: KiteonTheme.light(),
            home: ImageAnnotatorPage(
              imageBytes: _kValidPngBytes,
              strings: KiteonStrings(isZh),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('annotator_canvas')), findsOneWidget);
      expect(tester.takeException(), isNull);
    }

    // Fail-closed retry screen renders retry button when secure storage read fails for configured lock
    final hintBlob = InMemoryBlobStore();
    await hintBlob.write('app_lock_configured_hint_v1', '1');
    final errLock = AppLockController(
      _ThrowingKeyValueStore(),
      hintStore: hintBlob,
      onScreenSecurityChanged: (_) {},
    );
    final ctrl =
        SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
    await tester.pumpWidget(KiteonApp(
        key: const ValueKey('retry_app'), controller: ctrl, appLock: errLock));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('app_lock_screen')), findsOneWidget);
    expect(find.byKey(const Key('app_lock_retry_btn')), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    ctrl.dispose();
    errLock.dispose();

    // Inactive privacy shield renders cleanly when appLock is enabled and enters inactive state
    final kv = InMemoryKeyValueStore();
    final veilLock = AppLockController(kv, onScreenSecurityChanged: (_) {});
    await veilLock.enablePin('1357');
    final veilCtrl = SessionController(hostStore: HostStore(kv));
    await tester.pumpWidget(KiteonApp(
        key: const ValueKey('veil_app'),
        controller: veilCtrl,
        appLock: veilLock));
    await tester.pumpAndSettle();
    // Unlock cold-start lock
    await tester.enterText(find.byKey(const Key('app_lock_pin_field')), '1357');
    await tester.tap(find.byKey(const Key('app_lock_unlock_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('app_lock_screen')), findsNothing);

    veilLock.onAppInactive();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('app_privacy_shield')), findsOneWidget);
    veilLock.onAppResumed();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('app_privacy_shield')), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    veilCtrl.dispose();
    veilLock.dispose();
  });
}

class _WriteFailingKeyValueStore implements SecureKeyValueStore {
  @override
  Future<String?> read(String key) async => null;

  @override
  Future<void> write(String key, String value) async =>
      throw StateError('Keychain write rejected');

  @override
  Future<void> delete(String key) async {}
}

class _SlowConnectDemoClient extends DemoKiteonClient {
  _SlowConnectDemoClient(super.options);

  @override
  Future<ServerReadyInfo> connect() async {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    return super.connect();
  }
}

class _TrackingDemoClient extends DemoKiteonClient {
  _TrackingDemoClient(super.options, {required this.onSubscribeAfterSeq});

  final void Function(int afterSeq) onSubscribeAfterSeq;

  @override
  Future<SyncBatch> subscribeThread(String threadId,
      {int afterSeq = 0, String? syncEpoch}) {
    onSubscribeAfterSeq(afterSeq);
    return super
        .subscribeThread(threadId, afterSeq: afterSeq, syncEpoch: syncEpoch);
  }
}

class _TurnInProgressDemoClient extends DemoKiteonClient {
  _TurnInProgressDemoClient(super.options);

  @override
  Future<void> sendPrompt(
    String threadId,
    String text, {
    List<PromptImageAttachment> attachments = const [],
    String? clientMessageId,
    String? delivery,
  }) async {
    throw KiteonClientException('Turn already in progress',
        code: 'TURN_IN_PROGRESS');
  }
}

class _ThrowingKeyValueStore implements SecureKeyValueStore {
  @override
  Future<String?> read(String key) async =>
      throw StateError('Keychain temporarily unavailable');

  @override
  Future<void> write(String key, String value) async {}

  @override
  Future<void> delete(String key) async {}
}
