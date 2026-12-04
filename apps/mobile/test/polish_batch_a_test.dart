import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/state/ui_prefs.dart';
import 'package:kiteon_mobile/ui/conversation_pane.dart';
import 'package:kiteon_mobile/ui/kiteon_app.dart';
import 'package:kiteon_mobile/ui/session_controls_sheet.dart';
import 'package:kiteon_mobile/ui/slash_command_menu.dart';

void main() {
  test('formatCompactTokens and filterSlashCommands handle edge cases deterministically', () {
    expect(formatCompactTokens(-5), equals('0'));
    expect(formatCompactTokens(420), equals('420'));
    expect(formatCompactTokens(18400), equals('18.4k'));
    expect(formatCompactTokens(200000), equals('200k'));
    expect(formatCompactTokens(999499), equals('999k'));
    expect(formatCompactTokens(999500), equals('1.00M'));
    expect(formatCompactTokens(999999), equals('1.00M'));
    expect(formatCompactTokens(1250000), equals('1.25M'));

    const cmds = [
      SlashCommandInfo(name: ' plan ', description: 'Draft implementation plan'),
      SlashCommandInfo(name: 'PLAN', description: 'Duplicate differing only by case'),
      SlashCommandInfo(name: 'review', description: 'Audit git diff'),
      SlashCommandInfo(name: 'fix', description: 'Fix failing tests'),
    ];
    expect(filterSlashCommands('hello', cmds), isEmpty);
    expect(filterSlashCommands('/plan now', cmds), isEmpty);
    expect(filterSlashCommands('/', cmds).map((c) => c.name.trim()).toList(), equals(['plan', 'review', 'fix']));
    expect(filterSlashCommands('/PL', cmds).map((c) => c.name.trim()).toList(), equals(['plan']));
    expect(filterSlashCommands('/diff', cmds).map((c) => c.name.trim()).toList(), equals(['review']));
  });

  testWidgets(
    'Polish Batch A: recent workspaces quick-pick, unified session controls (model/reasoning/context), multiline composer & / slash autocomplete',
    (tester) async {
      tester.view.physicalSize = const Size(1000, 760);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final controller = SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
      addTearDown(controller.dispose);
      await controller.initialize();

      await tester.pumpWidget(KiteonApp(controller: controller));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('enter_demo_btn')));
      await tester.pumpAndSettle();

      // 1. Recent Workspaces deduplicated from loaded threads and clickable in New Thread dialog
      expect(
        controller.recentWorkspaces,
        equals(['/workspace/api-gateway', '/workspace/kiteon-mobile']),
      );
      await tester.tap(find.byKey(const Key('create_thread_btn')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('recent_ws_chip_0')), findsOneWidget);
      expect(find.byKey(const Key('recent_ws_chip_1')), findsOneWidget);
      await tester.tap(find.byKey(const Key('recent_ws_chip_1')));
      await tester.pumpAndSettle();

      final cwdField = tester.widget<TextField>(find.byKey(const Key('new_thread_cwd_field')));
      expect(cwdField.controller!.text, equals('/workspace/kiteon-mobile'));
      await tester.tap(find.byKey(const Key('confirm_create_thread_btn')));
      await tester.pumpAndSettle();
      expect(controller.activeThread?.cwd, equals('/workspace/kiteon-mobile'));

      // 2. Unified Session Controls sheet: Context usage hairline + card, Model & Reasoning switches
      await tester.tap(find.byKey(const Key('thread_row_demo_thr_ui')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('context_usage_hairline')), findsOneWidget);
      await tester.tap(find.byKey(const Key('composer_model_chip')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('session_context_usage_card')), findsOneWidget);
      expect(find.textContaining('18.4k / 200k'), findsOneWidget);

      // Switch model to gemini-2.5-flash
      await tester.tap(find.byKey(const Key('config_choice_model_gemini-2.5-flash')));
      await tester.pumpAndSettle();
      expect(controller.activeTimeline?.config.currentModelId, equals('gemini-2.5-flash'));

      // Reopen sheet & switch reasoning level to high (slider keeps sheet open until dismissed)
      await tester.tap(find.byKey(const Key('composer_model_chip')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('config_choice_thought_level_high')));
      await tester.pumpAndSettle();
      final thoughtOpt = controller.activeTimeline!.config.configOptions
          .firstWhere((o) => o.id == 'thought_level');
      expect(thoughtOpt.currentValue, equals('high'));
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      // 3. Slash command autocomplete popover + multiline composer
      final promptWidget = tester.widget<TextField>(find.byKey(const Key('prompt_input_field')));
      expect(promptWidget.keyboardType, equals(TextInputType.multiline));
      expect(promptWidget.maxLines, equals(5));

      await tester.enterText(find.byKey(const Key('prompt_input_field')), '/p');
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('slash_command_menu')), findsOneWidget);
      expect(find.byKey(const Key('slash_cmd_plan')), findsOneWidget);

      await tester.tap(find.byKey(const Key('slash_cmd_plan')));
      await tester.pumpAndSettle();
      expect(promptWidget.controller!.text, equals('/plan '));
      expect(find.byKey(const Key('slash_command_menu')), findsNothing);

      // Send a multiline prompt and confirm contextUsed advances via usage_update
      final usedBefore = controller.activeTimeline!.config.contextUsed!;
      await tester.enterText(
        find.byKey(const Key('prompt_input_field')),
        '/plan Step 1: audit\nStep 2: verify',
      );
      await tester.tap(find.byKey(const Key('send_prompt_btn')));
      await tester.pumpAndSettle();

      expect(controller.activeTimeline!.config.contextUsed!, greaterThan(usedBefore));
      expect(
        controller.activeTimeline!.entries.any(
          (e) => e.kind == TimelineEntryKind.userMessage && e.text.contains('Step 1: audit\nStep 2: verify'),
        ),
        isTrue,
      );
    },
  );

  testWidgets('Polish Batch A: narrow 360dp @ 1.4x EN/ZH has zero overflow across controls, slash menu & multiline input',
      (tester) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1.0;
    tester.platformDispatcher.textScaleFactorTestValue = 1.4;
    addTearDown(() {
      tester.platformDispatcher.clearTextScaleFactorTestValue();
      tester.view.reset();
    });

    final prefs = UiPrefsController(InMemoryBlobStore());
    addTearDown(prefs.dispose);
    final controller = SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
    addTearDown(controller.dispose);
    await controller.initialize();

    await tester.pumpWidget(KiteonApp(controller: controller, uiPrefs: prefs));
    await tester.pumpAndSettle();

    await controller.enterDemoMode();
    await tester.pumpAndSettle();

    // Open New Thread dialog with Recent Workspaces + 2 Engine chips at 360dp @ 1.4x
    await tester.tap(find.byKey(const Key('create_thread_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('recent_ws_chip_0')), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    // Open completed thread (diffs + engine switcher + mode pill + model pill + context bar)
    await tester.tap(find.byKey(const Key('thread_row_demo_thr_ui')));
    await tester.pumpAndSettle();

    // Trigger slash command menu + multiline text at 360dp @ 1.4x
    await tester.enterText(find.byKey(const Key('prompt_input_field')), '/');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('slash_command_menu')), findsOneWidget);

    await tester.enterText(
      find.byKey(const Key('prompt_input_field')),
      'Line 1\nLine 2\nLine 3\nLine 4\nLine 5\nLine 6',
    );
    await tester.pumpAndSettle();

    // Open Session Controls sheet in EN, then switch to ZH and reopen
    await tester.tap(find.byKey(const Key('composer_model_chip')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('session_context_usage_card')), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    await prefs.setLocale(const Locale('zh', 'CN'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('composer_model_chip')));
    await tester.pumpAndSettle();
    expect(find.text('模型'), findsOneWidget);
    expect(find.textContaining('思考强度'), findsOneWidget);
    expect(find.text('上下文占用'), findsOneWidget);

    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Batch A audit review regressions: tight keyboard + attachment + slash menu zero overflow, live sheet status, POSIX case recentWorkspaces',
    (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      tester.platformDispatcher.textScaleFactorTestValue = 1.4;
      addTearDown(() {
        tester.platformDispatcher.clearTextScaleFactorTestValue();
        tester.view.reset();
      });

      final tinyPng = Uint8List.fromList(const [
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
        0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
        0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
        0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
        0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
      ]);

      final controller = SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
      addTearDown(controller.dispose);
      await controller.initialize();

      await tester.pumpWidget(
        KiteonApp(
          controller: controller,
          onPickImage: () async => PickedImageData(
            bytes: tinyPng,
            mimeType: 'image/png',
            fileName: 'shot.png',
          ),
        ),
      );
      await tester.pumpAndSettle();

      await controller.enterDemoMode();
      // Verify POSIX case preservation vs Windows case-insensitive dedup in recentWorkspaces
      await controller.createThread('/workspace/App');
      await controller.createThread('/workspace/app');
      await controller.createThread(r'C:\Proj\One\');
      await controller.createThread('c:/proj//one');
      expect(controller.recentWorkspaces.contains('/workspace/App'), isTrue);
      expect(controller.recentWorkspaces.contains('/workspace/app'), isTrue);
      expect(
        controller.recentWorkspaces.where((p) => p.toLowerCase().contains('proj')).length,
        equals(1),
      );

      // P1 regression: open thread with 300dp keyboard + attachment + slash menu simultaneously
      await controller.selectThread('demo_thr_ui');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('composer_add_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('attach_image_btn')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('prompt_input_field')), '/');
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('slash_command_menu')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // P2-2 regression: SessionControlsSheet updates Switch Engine row live when waiting_permission -> idle
      tester.view.viewInsets = FakeViewPadding.zero;
      await controller.selectThread('demo_thr_auth');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('composer_model_chip')));
      await tester.pumpAndSettle();
      final busyRow = tester.widget<ListTile>(find.byKey(const Key('session_controls_switch_engine_row')));
      expect(busyRow.onTap, isNull);

      // Approve permission while sheet stays open -> row becomes enabled live!
      await controller.replyPermission(requestId: 'demo_perm_1', outcome: 'selected', optionId: 'allow_once');
      await tester.pumpAndSettle();
      final idleRow = tester.widget<ListTile>(find.byKey(const Key('session_controls_switch_engine_row')));
      expect(idleRow.onTap, isNotNull);
      expect(tester.takeException(), isNull);
    },
  );
}
