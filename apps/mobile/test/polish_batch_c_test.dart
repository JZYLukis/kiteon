import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_mobile/core/error_format.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/state/draft_store.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/send_queue_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/ui/kiteon_app.dart';
import 'package:kiteon_mobile/ui/markdown_view.dart';
import 'package:kiteon_mobile/ui/task_home_model.dart';

void main() {
  test('formatRelativeTime formats EN and ZH relative timestamps across boundaries cleanly', () {
    const en = KiteonStrings(false);
    const zh = KiteonStrings(true);
    final now = DateTime(2026, 6, 15, 14, 30);

    expect(formatRelativeTime(0, en, now: now), isEmpty);
    expect(
      formatRelativeTime(now.subtract(const Duration(seconds: 25)).millisecondsSinceEpoch, en, now: now),
      equals('Just now'),
    );
    expect(
      formatRelativeTime(now.subtract(const Duration(seconds: 25)).millisecondsSinceEpoch, zh, now: now),
      equals('刚刚'),
    );
    expect(
      formatRelativeTime(now.subtract(const Duration(minutes: 7)).millisecondsSinceEpoch, en, now: now),
      equals('7m ago'),
    );
    expect(
      formatRelativeTime(now.subtract(const Duration(minutes: 7)).millisecondsSinceEpoch, zh, now: now),
      equals('7 分钟前'),
    );
    expect(
      formatRelativeTime(now.subtract(const Duration(hours: 3)).millisecondsSinceEpoch, en, now: now),
      equals('3h ago'),
    );
    expect(
      formatRelativeTime(DateTime(2026, 6, 14, 18, 0).millisecondsSinceEpoch, en, now: now),
      equals('Yesterday'),
    );
    expect(
      formatRelativeTime(DateTime(2026, 6, 14, 18, 0).millisecondsSinceEpoch, zh, now: now),
      equals('昨天'),
    );
    expect(
      formatRelativeTime(DateTime(2026, 6, 11, 10, 0).millisecondsSinceEpoch, en, now: now),
      equals('4d ago'),
    );
    expect(
      formatRelativeTime(DateTime(2026, 5, 2, 10, 0).millisecondsSinceEpoch, en, now: now),
      equals('05-02'),
    );
  });

  testWidgets(
    'Batch C UI: long-press thread rename/delete, draft & queue badges, relative timestamps, and 360dp @ 1.4x EN/ZH zero overflow',
    (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      tester.platformDispatcher.textScaleFactorTestValue = 1.4;
      addTearDown(() {
        tester.platformDispatcher.clearTextScaleFactorTestValue();
        tester.view.reset();
      });

      final blob = InMemoryBlobStore();
      final drafts = DraftStore(blob);
      final queue = SendQueueStore(blob);
      final controller = SessionController(
        hostStore: HostStore(InMemoryKeyValueStore()),
        draftStore: drafts,
        sendQueueStore: queue,
        isAutoDrainEnabled: () => false,
      );
      addTearDown(() {
        controller.dispose();
        drafts.dispose();
        queue.dispose();
      });
      await controller.initialize();
      expect(await controller.enterDemoMode(), isTrue);

      // Seed both a draft and a queued prompt on demo_thr_ui
      drafts.setDraft('demo', 'demo_thr_ui', 'Unfinished draft text');
      await queue.enqueue(hostKey: 'demo', threadId: 'demo_thr_ui', text: 'Queued item 1');

      await tester.pumpWidget(KiteonApp(controller: controller, draftStore: drafts));
      await tester.pumpAndSettle();

      // 1. Relative timestamp + Draft + Queued badges visible with zero overflow
      expect(find.byKey(const Key('thread_time_demo_thr_ui')), findsOneWidget);
      expect(find.byKey(const Key('thread_draft_badge_demo_thr_ui')), findsOneWidget);
      expect(find.byKey(const Key('thread_queue_badge_demo_thr_ui')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 2. Long-press thread row -> Rename thread
      await tester.longPress(find.byKey(const Key('thread_row_demo_thr_ui')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('thread_actions_sheet')), findsOneWidget);
      await tester.tap(find.byKey(const Key('thread_action_rename')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('rename_thread_field')), 'Custom Contrast Audit');
      await tester.tap(find.byKey(const Key('confirm_rename_thread_btn')));
      await tester.pumpAndSettle();
      expect(find.text('Custom Contrast Audit'), findsOneWidget);
      expect(controller.threads.any((t) => t.title == 'Custom Contrast Audit'), isTrue);

      // 3. Switch to Simplified Chinese via Settings at 360dp @ 1.4x and verify badges & delete active/waiting thread
      await tester.tap(find.byKey(const Key('settings_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.descendant(
        of: find.byKey(const Key('settings_locale_segment')),
        matching: find.text('中文'),
      ));
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('草稿'), findsOneWidget);
      expect(find.text('待发 1'), findsOneWidget);

      // Delete demo_thr_ui -> clears its draft & send queue too!
      await tester.longPress(find.byKey(const Key('thread_row_demo_thr_ui')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('thread_action_delete')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('confirm_delete_thread_btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('thread_row_demo_thr_ui')), findsNothing);
      expect(drafts.hasDraft('demo', 'demo_thr_ui'), isFalse);
      expect(queue.itemsFor('demo', 'demo_thr_ui'), isEmpty);

      // Delete active/waiting_permission thread demo_thr_auth -> warning text mentions active state
      await tester.longPress(find.byKey(const Key('thread_row_demo_thr_auth')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('thread_action_delete')));
      await tester.pumpAndSettle();
      expect(find.textContaining('正在运行或等待审批'), findsOneWidget);
      await tester.tap(find.byKey(const Key('confirm_delete_thread_btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('thread_row_demo_thr_auth')), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Batch C UI: tapping a local file path link in Markdown copies the decoded path', (tester) async {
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

    await tester.pumpWidget(
      MaterialApp(
        theme: buildKiteonTheme(Brightness.light),
        home: const Scaffold(
          body: Padding(
            padding: EdgeInsets.all(16),
            child: KiteonMarkdownView(
              data: '[pkce.ts](/workspace/api-gateway/src/auth/pkce.ts)',
              strings: KiteonStrings(true),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('pkce.ts', findRichText: true));
    await tester.pumpAndSettle();
    expect(copied, equals('/workspace/api-gateway/src/auth/pkce.ts'));
    expect(find.textContaining('已复制路径'), findsOneWidget);
  });

  testWidgets(
    'Batch C Flash review regressions: timeline title updates out-of-band, THREAD_NOT_FOUND/INVALID_TITLE localized, control chars rejected, live sheet disables on remote delete',
    (tester) async {
      // P2-4: formatUserFriendlyError maps THREAD_NOT_FOUND and INVALID_TITLE cleanly
      const en = KiteonStrings(false);
      const zh = KiteonStrings(true);
      expect(
        formatUserFriendlyError('KiteonClientException(THREAD_NOT_FOUND: Thread not found: thr_123)', zh),
        equals(zh.errThreadNotFound),
      );
      expect(
        formatUserFriendlyError('KiteonClientException(INVALID_TITLE: Invalid thread title)', en),
        equals(en.errInvalidThreadTitle),
      );

      // P2-2: Out-of-band thread rename updates cached/existing ThreadTimelineState.title
      final controller = SessionController(
        hostStore: HostStore(InMemoryKeyValueStore()),
        isAutoDrainEnabled: () => false,
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      expect(await controller.enterDemoMode(), isTrue);

      await controller.selectThread('demo_thr_ui');
      expect(controller.activeTimeline?.title, equals('Add monochrome theme contrast guard'));
      await controller.selectThread('demo_thr_docs'); // unsubscribe demo_thr_ui
      expect(await controller.renameThread('demo_thr_ui', 'Renamed Offline-Ready Title'), isTrue);
      await controller.selectThread('demo_thr_ui');
      expect(controller.activeTimeline?.title, equals('Renamed Offline-Ready Title'));

      // P2-4: DemoKiteonClient rejects control characters with INVALID_TITLE
      expect(await controller.renameThread('demo_thr_ui', 'Bad\tTitle'), isFalse);
      expect(controller.lastError, contains('INVALID_TITLE'));

      // P2-4 & P3-6 UI: _RenameThreadDialog rejects control chars inline, and open sheet disables on remote delete
      await controller.selectThread(null);
      await tester.pumpWidget(KiteonApp(controller: controller));
      await tester.pumpAndSettle();

      await tester.longPress(find.byKey(const Key('thread_row_demo_thr_ui')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('thread_action_rename')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('rename_thread_field')), 'Bad\tTab');
      await tester.tap(find.byKey(const Key('confirm_rename_thread_btn')));
      await tester.pumpAndSettle();
      // Dialog stays open with inline validation error inside AlertDialog
      expect(find.byKey(const Key('rename_thread_field')), findsOneWidget);
      expect(
        find.descendant(of: find.byType(AlertDialog), matching: find.text(en.errInvalidThreadTitle)),
        findsOneWidget,
      );
      await tester.tap(find.text(en.cancel));
      await tester.pumpAndSettle();

      // Open actions sheet, then delete thread underneath -> sheet live-disables actions
      await tester.longPress(find.byKey(const Key('thread_row_demo_thr_ui')));
      await tester.pumpAndSettle();
      expect(tester.widget<ListTile>(find.byKey(const Key('thread_action_delete'))).enabled, isTrue);
      await controller.deleteThread('demo_thr_ui');
      await tester.pumpAndSettle();
      expect(tester.widget<ListTile>(find.byKey(const Key('thread_action_delete'))).enabled, isFalse);
      expect(find.text(en.errThreadNotFound), findsOneWidget);
    },
  );
}
