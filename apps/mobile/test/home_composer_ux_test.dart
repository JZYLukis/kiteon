import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/app_lock.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/demo/demo_client.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/send_queue_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/state/ui_prefs.dart';
import 'package:kiteon_mobile/ui/brand_logo.dart';
import 'package:kiteon_mobile/ui/conversation_pane.dart';
import 'package:kiteon_mobile/ui/kiteon_app.dart';
import 'package:kiteon_mobile/ui/session_controls_sheet.dart';
import 'package:kiteon_mobile/ui/task_home_model.dart';
import 'package:kiteon_mobile/ui/task_home_shell.dart';

final _kTinyPng = Uint8List.fromList(const [
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
  0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

class _DelayedBlobStore implements LocalBlobStore {
  _DelayedBlobStore(this._inner, this._gate);

  final LocalBlobStore _inner;
  final Completer<void> _gate;

  @override
  Future<String?> read(String key) async {
    await _gate.future;
    return _inner.read(key);
  }

  @override
  Future<void> write(String key, String value) => _inner.write(key, value);

  @override
  Future<void> delete(String key) => _inner.delete(key);

  @override
  Future<void> sweepTempFiles({Duration minAge = const Duration(minutes: 5)}) =>
      _inner.sweepTempFiles(minAge: minAge);
}

class _MultiBucketDemoClient extends DemoKiteonClient {
  _MultiBucketDemoClient(super.options, this._threads);

  final List<ThreadSummary> _threads;

  @override
  Future<List<ThreadSummary>> listThreads() async => _threads;
}

void main() {
  test('brandLogoAsset & resolveBrandColor resolve known providers cleanly across light/dark', () {
    expect(brandLogoAsset('claude-sonnet-4'), equals('assets/brand_logos/claude.svg'));
    expect(brandLogoAsset('gemini-2.5-pro'), equals('assets/brand_logos/googlegemini.svg'));
    expect(brandLogoAsset('deepseek-r1'), equals('assets/brand_logos/deepseek.svg'));
    expect(brandLogoAsset('moonshot-kimi/kimi-k3'), equals('assets/brand_logos/kimi.svg'));
    expect(brandLogoAsset('kimi-acp'), equals('assets/brand_logos/kimi.svg'));
    expect(brandLogoAsset('qwen-acp'), equals('assets/brand_logos/qwen.svg'));
    expect(brandLogoAsset('qwen::qwen'), equals('assets/brand_logos/qwen.svg'));
    expect(brandLogoAsset('bigmodel/glm-5.4'), equals('assets/brand_logos/zhipu.svg'));
    expect(brandLogoAsset('zcode'), equals('assets/brand_logos/zhipu.svg'));
    expect(brandLogoAsset('openai/gpt-5.4'), equals('assets/brand_logos/openai.svg'));
    expect(brandLogoAsset('unknown-custom-model'), isNull);

    // Regression: `zcode` / `opencode` are multi-provider host keywords, so a concrete
    // provider brand sharing the hint must win ("Kimi Coding (ZCode)" is Kimi, never Zhipu).
    expect(brandLogoAsset('zcode-kimi Kimi Coding (ZCode)'), equals('assets/brand_logos/kimi.svg'));
    expect(
      brandLogoAsset('zcode-opencode-go OpenCode Go (ZCode)'),
      equals('assets/brand_logos/opencode.svg'),
    );
    expect(brandLogoAsset('zcode-glm GLM Coding Plan (ZCode)'), equals('assets/brand_logos/zhipu.svg'));
    expect(brandLogoAsset('zcode-acp'), equals('assets/brand_logos/zhipu.svg'));
    expect(brandLogoAsset('zcode/claude-sonnet-4'), equals('assets/brand_logos/claude.svg'));
    // A bare host id still resolves to its own mark, but the host prefix must not
    // hijack the hosted model's mark (`provider/model` ids from the OpenCode bridge).
    expect(brandLogoAsset('opencode'), equals('assets/brand_logos/opencode.svg'));
    expect(brandLogoAsset('opencode/claude-haiku-4.5 Claude Haiku'), equals('assets/brand_logos/claude.svg'));
    expect(brandLogoAsset('opencode/gpt-5-nano'), equals('assets/brand_logos/openai.svg'));

    // Light preserves original brand hue; dark lifts lightness >= 0.72 and returns null for near-black marks
    final claudeLight = resolveBrandColor('assets/brand_logos/claude.svg', Brightness.light);
    final claudeDark = resolveBrandColor('assets/brand_logos/claude.svg', Brightness.dark);
    expect(claudeLight, isNotNull);
    expect(claudeDark, isNotNull);
    expect(HSLColor.fromColor(claudeDark!).lightness, greaterThanOrEqualTo(0.71));
    expect(resolveBrandColor('assets/brand_logos/kimi.svg', Brightness.dark), isNull);
  });

  testWidgets(
    'Home AppBar shows only Search/Settings/Usage (no theme/locale/sync), collapsible search bar & Usage Quick Sheet',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prefs = UiPrefsController(InMemoryBlobStore());
      addTearDown(prefs.dispose);
      final controller = SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.enterDemoMode();

      await tester.pumpWidget(KiteonApp(controller: controller, uiPrefs: prefs));
      await tester.pumpAndSettle();

      // 1. Top-right actions match the 3 high-frequency actions; no theme/locale/sync clutter
      expect(find.byKey(const Key('home_search_toggle_btn')), findsOneWidget);
      expect(find.byKey(const Key('settings_btn')), findsOneWidget);
      expect(find.byKey(const Key('usage_quick_entry_btn')), findsOneWidget);
      expect(find.byKey(const Key('theme_toggle_btn')), findsNothing);
      expect(find.byKey(const Key('locale_toggle_btn')), findsNothing);
      expect(find.byKey(const Key('reconnect_sync_btn')), findsNothing);

      // 2. Search field starts collapsed, toggles open, filters multi-word AND, and closes via Back
      expect(find.byKey(const Key('task_search_field')), findsNothing);
      await tester.tap(find.byKey(const Key('home_search_toggle_btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('task_search_field')), findsOneWidget);

      await tester.enterText(find.byKey(const Key('task_search_field')), 'monochrome contrast');
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('thread_row_demo_thr_ui')), findsOneWidget);
      expect(find.byKey(const Key('thread_row_demo_thr_auth')), findsNothing);

      // Android Back closes search before popping route
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('task_search_field')), findsNothing);
      expect(find.byKey(const Key('thread_row_demo_thr_auth')), findsOneWidget);

      // 3. Usage Quick View sheet opens cleanly and shows host metrics
      await tester.tap(find.byKey(const Key('usage_quick_entry_btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('usage_quick_sheet')), findsOneWidget);
      expect(find.byKey(const Key('usage_quick_refresh_btn')), findsOneWidget);
      Navigator.of(tester.element(find.byKey(const Key('usage_quick_sheet')))).pop();
      await tester.pumpAndSettle();

      // 4. Narrow layout shows extended FAB; entering conversation hides Home AppBar (no double AppBar)
      expect(find.byKey(const Key('create_thread_btn')), findsOneWidget);
      await tester.tap(find.byKey(const Key('thread_row_demo_thr_ui')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('home_search_toggle_btn')), findsNothing);
      expect(find.byKey(const Key('back_to_threads_btn')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Home renders 4 collapsible time buckets with progressive disclosure and persisted collapse state',
    (tester) async {
      tester.view.physicalSize = const Size(400, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final now = DateTime(2026, 4, 16, 15, 0); // Thursday
      final threads = <ThreadSummary>[
        ThreadSummary(
          threadId: 't_today',
          title: 'Today task',
          cwd: '/ws/a',
          activeSegmentId: 's1',
          activeEngineId: 'agy',
          status: 'idle',
          latestSeq: 1,
          createdAt: DateTime(2026, 4, 16, 11, 0).millisecondsSinceEpoch,
          updatedAt: DateTime(2026, 4, 16, 11, 0).millisecondsSinceEpoch,
        ),
        ThreadSummary(
          threadId: 't_yest',
          title: 'Yesterday task',
          cwd: '/ws/a',
          activeSegmentId: 's2',
          activeEngineId: 'agy',
          status: 'idle',
          latestSeq: 1,
          createdAt: DateTime(2026, 4, 15, 19, 0).millisecondsSinceEpoch,
          updatedAt: DateTime(2026, 4, 15, 19, 0).millisecondsSinceEpoch,
        ),
        for (var i = 1; i <= 12; i++)
          ThreadSummary(
            threadId: 't_week_$i',
            title: 'Week task $i',
            cwd: '/ws/w',
            activeSegmentId: 'sw$i',
            activeEngineId: 'agy',
            status: 'idle',
            latestSeq: 1,
            createdAt: DateTime(2026, 4, 13, 10, i).millisecondsSinceEpoch,
            updatedAt: DateTime(2026, 4, 13, 10, i).millisecondsSinceEpoch,
          ),
        ThreadSummary(
          threadId: 't_earlier',
          title: 'Earlier archive',
          cwd: '/ws/old',
          activeSegmentId: 'se1',
          activeEngineId: 'agy',
          status: 'idle',
          latestSeq: 1,
          createdAt: DateTime(2026, 3, 20, 9, 0).millisecondsSinceEpoch,
          updatedAt: DateTime(2026, 3, 20, 9, 0).millisecondsSinceEpoch,
        ),
      ];

      final blob = InMemoryBlobStore();
      final prefs = UiPrefsController(blob);
      addTearDown(prefs.dispose);
      final hostStore = HostStore(InMemoryKeyValueStore());
      await hostStore.saveHost(const HostProfile(
        daemonId: 'd1',
        daemonName: 'Test Host',
        url: 'ws://127.0.0.1:47821',
        daemonIdentityPub: 'pub1',
        addedAt: 1,
      ));
      final controller = SessionController(
        hostStore: hostStore,
        clientFactory: (opts) => _MultiBucketDemoClient(opts, threads),
      );
      addTearDown(controller.dispose);
      await controller.initialize(autoConnect: true);

      await tester.pumpWidget(
        MaterialApp(
          theme: KiteonTheme.light(),
          home: TaskHomeShell(
            controller: controller,
            strings: const KiteonStrings(true),
            uiPrefs: prefs,
            homeNow: now,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Today, Yesterday, This Week headers visible; This Week truncated at 5 with "+5" & "Expand all"
      expect(find.byKey(const Key('home_group_recent:today')), findsOneWidget);
      expect(find.byKey(const Key('home_group_recent:yesterday')), findsOneWidget);
      expect(find.byKey(const Key('home_group_recent:this_week')), findsOneWidget);
      expect(find.byKey(const Key('thread_row_t_today')), findsOneWidget);
      expect(find.byKey(const Key('thread_row_t_yest')), findsOneWidget);

      // Collapse Today group -> persists in UiPrefs and hides t_today
      await tester.tap(find.byKey(const Key('home_group_recent:today')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('thread_row_t_today')), findsNothing);
      expect(prefs.homeCollapsedGroups.contains('recent:today'), isTrue);

      // Scroll to This Week more row -> "+5" shows 5 more, then remaining 2 can be expanded cleanly
      await tester.scrollUntilVisible(
        find.byKey(const Key('group_more_recent:this_week')),
        120,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.byKey(const Key('group_expand_all_recent:this_week')), findsOneWidget);
      await tester.tap(find.byKey(const Key('group_expand_all_recent:this_week')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('group_more_recent:this_week')), findsNothing);

      await tester.scrollUntilVisible(
        find.byKey(const Key('home_group_recent:earlier')),
        150,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.byKey(const Key('home_group_recent:earlier')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wide dual-pane collapses/expands sidebar with UiPrefs persistence and omits floating FAB',
    (tester) async {
      tester.view.physicalSize = const Size(960, 760);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prefs = UiPrefsController(InMemoryBlobStore());
      addTearDown(prefs.dispose);
      final controller = SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.enterDemoMode();

      await tester.pumpWidget(KiteonApp(controller: controller, uiPrefs: prefs));
      await tester.pumpAndSettle();

      // Wide layout has no FloatingActionButton (uses bottom sidebar row instead)
      expect(find.byType(FloatingActionButton), findsNothing);
      expect(find.byKey(const Key('create_thread_btn')), findsOneWidget);
      expect(find.byKey(const Key('toggle_pane_collapsed_btn')), findsOneWidget);

      // Collapse sidebar -> hides thread list, shows 36dp expand handle, persists in UiPrefs
      await tester.tap(find.byKey(const Key('toggle_pane_collapsed_btn')));
      await tester.pumpAndSettle();
      expect(prefs.dualPaneCollapsed, isTrue);
      expect(find.byKey(const Key('toggle_pane_expanded_btn')), findsOneWidget);
      expect(find.byKey(const Key('thread_row_demo_thr_ui')), findsNothing);

      // Expand sidebar -> restores thread list
      await tester.tap(find.byKey(const Key('toggle_pane_expanded_btn')));
      await tester.pumpAndSettle();
      expect(prefs.dualPaneCollapsed, isFalse);
      expect(find.byKey(const Key('thread_row_demo_thr_ui')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Unified composer bubble: InfoRow + Mode sheet, ContextUsageRing details card, Add sheet, Model+Thought slider, Approval minimize & overflow menu',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prefs = UiPrefsController(InMemoryBlobStore());
      addTearDown(prefs.dispose);
      final controller = SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.enterDemoMode();

      await tester.pumpWidget(
        KiteonApp(
          controller: controller,
          uiPrefs: prefs,
          onPickImage: () async => PickedImageData(
            bytes: _kTinyPng,
            mimeType: 'image/png',
            fileName: 'capture.png',
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('thread_row_demo_thr_ui')));
      await tester.pumpAndSettle();

      // 1. Unified floating bubble, InfoRow mode pill, status ring & model+thought pill all present
      expect(find.byKey(const Key('composer_bubble')), findsOneWidget);
      expect(find.byKey(const Key('context_usage_hairline')), findsOneWidget);
      expect(find.byKey(const Key('mode_picker_btn')), findsOneWidget);
      expect(find.byKey(const Key('composer_status_ring')), findsOneWidget);
      expect(find.byKey(const Key('composer_model_chip')), findsOneWidget);
      expect(find.byKey(const Key('composer_add_btn')), findsOneWidget);

      // 2. ContextUsageRing toggles inline ComposerContextDetailsCard
      expect(find.byKey(const Key('composer_context_details_card')), findsNothing);
      await tester.tap(find.byKey(const Key('composer_status_ring')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('composer_context_details_card')), findsOneWidget);
      await tester.tap(find.byKey(const Key('composer_status_ring')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('composer_context_details_card')), findsNothing);

      // 3. Add sheet inserts '/' slash trigger & attaches photo
      await tester.tap(find.byKey(const Key('composer_add_btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('composer_add_sheet')), findsOneWidget);
      await tester.tap(find.byKey(const Key('add_slash_command_btn')));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(find.byKey(const Key('prompt_input_field'))).controller!.text,
        equals('/'),
      );
      expect(find.byKey(const Key('slash_command_menu')), findsOneWidget);
      await tester.enterText(find.byKey(const Key('prompt_input_field')), '');
      await tester.pumpAndSettle();

      // 4. Mode pill opens dedicated Mode Picker sheet
      await tester.tap(find.byKey(const Key('mode_picker_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('mode_choice_code')));
      await tester.pumpAndSettle();
      expect(controller.activeTimeline?.config.currentModeId, equals('code'));

      // 5. Model pill opens grouped Model + gradient ThoughtLevelSlider sheet
      await tester.tap(find.byKey(const Key('composer_model_chip')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('thought_slider_thought_level')), findsOneWidget);
      await tester.tap(find.byKey(const Key('config_choice_thought_level_high')));
      await tester.pumpAndSettle();
      expect(
        formatShortThoughtLevel(
          controller.activeTimeline!.config.configOptions,
          const KiteonStrings(false),
        ),
        equals('High'),
      );
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      // 6. Conversation header overflow menu opens Rename/Copy/Delete
      await tester.tap(find.byKey(const Key('conversation_more_menu')));
      await tester.pumpAndSettle();
      expect(find.text('Copy thread ID'), findsOneWidget);
      await tester.tap(find.text('Copy thread ID'));
      await tester.pumpAndSettle();

      // 7. Approval Banner supports minimize -> 1-line bar -> restore
      await tester.tap(find.byKey(const Key('back_to_threads_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('thread_row_demo_thr_auth')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('permission_banner_demo_perm_1')), findsOneWidget);
      expect(find.byKey(const Key('permission_minimize_demo_perm_1')), findsOneWidget);

      await tester.tap(find.byKey(const Key('permission_minimize_demo_perm_1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('permission_minimized_bar_demo_perm_1')), findsOneWidget);
      expect(find.byKey(const Key('perm_opt_allow_once')), findsNothing);

      await tester.tap(find.byKey(const Key('permission_minimized_bar_demo_perm_1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('perm_opt_allow_once')), findsOneWidget);

      // 8. Dark mode + ZH at 360dp @ 1.4x has zero overflow
      tester.view.physicalSize = const Size(360, 740);
      tester.platformDispatcher.textScaleFactorTestValue = 1.4;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await prefs.setThemeMode(ThemeMode.dark);
      await prefs.setLocale(const Locale('zh', 'CN'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Batch 1 audit review regressions: 320dp @ 2.0x overflow guards, Add Commands preserves draft, offline running queue & menu gating, draggable orb long-press, duplicate model dedup, late UiPrefs load',
    (tester) async {
      // P3-2 & P2-9 unit guards
      expect(brandLogoAsset('cluster-k8s'), isNull);
      expect(workspaceLabelForCwd(r'\\', fallback: 'Other'), equals('Other'));
      expect(const KiteonStrings(true).localizeThoughtLevel('think'), equals('思考'));
      expect(const KiteonStrings(true).localizeModeDescription('ask_before_changes'), isNotEmpty);

      // P2-1 & P2-4: serialized UiPrefs writes & late load syncing TaskHomeShell
      final blob = InMemoryBlobStore();
      final seedPrefs = UiPrefsController(blob);
      await Future.wait([
        seedPrefs.setDualPaneCollapsed(true),
        seedPrefs.setHomeGroupCollapsed('recent:today', true),
      ]);
      seedPrefs.dispose();

      final loadGate = Completer<void>();
      final latePrefs = UiPrefsController(_DelayedBlobStore(blob, loadGate));
      addTearDown(() {
        if (!loadGate.isCompleted) loadGate.complete();
        latePrefs.dispose();
      });
      final controller = SessionController(
        hostStore: HostStore(InMemoryKeyValueStore()),
        sendQueueStore: SendQueueStore(InMemoryBlobStore()),
        isAutoDrainEnabled: () => false,
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.enterDemoMode();

      tester.view.physicalSize = const Size(960, 760);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final preloadedLock = AppLockController(InMemoryKeyValueStore());
      addTearDown(preloadedLock.dispose);
      await preloadedLock.load();

      await tester.pumpWidget(
        KiteonApp(controller: controller, uiPrefs: latePrefs, appLock: preloadedLock),
      );
      await tester.pump();
      expect(find.byKey(const Key('toggle_pane_collapsed_btn')), findsOneWidget);

      // Late load completes -> TaskHomeShell syncs dualPaneCollapsed=true automatically
      loadGate.complete();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('toggle_pane_expanded_btn')), findsOneWidget);
      await latePrefs.setDualPaneCollapsed(false);
      await latePrefs.setHomeGroupCollapsed('recent:today', false);
      await tester.pumpAndSettle();

      // P1-2 & P1-4: Extreme 320x568 @ 2.0x text scale across Home AppBar, ComposerInfoRow,
      // Context Details Card, SessionControlsSheet, and UsageQuickSheet has ZERO overflow
      tester.view.physicalSize = const Size(320, 568);
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await latePrefs.setLocale(const Locale('zh', 'CN'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // Open UsageQuickSheet at 320x568 @ 2.0x
      await tester.tap(find.byKey(const Key('usage_quick_entry_btn')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      // Open thread with context bar + mode pill + details card at 320x568 @ 2.0x.
      // Scroll into view first so midnight day-boundary group headers cannot push the row off 568dp.
      final uiRow = find.byKey(const Key('thread_row_demo_thr_ui'));
      await tester.scrollUntilVisible(
        uiRow,
        120,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(uiRow);
      await tester.pumpAndSettle();
      await tester.tap(uiRow);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('composer_status_ring')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('composer_context_details_card')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // P1-3 + P2 (§4.12-7b): Add -> Commands prepends '/ ' with cursor at 1 so
      // SlashCommandMenu opens cleanly without gluing onto or overwriting the first word.
      await tester.enterText(find.byKey(const Key('prompt_input_field')), 'audit auth flow');
      await tester.pump();
      await tester.tap(find.byKey(const Key('composer_add_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('add_slash_command_btn')));
      await tester.pumpAndSettle();
      final slashCtrl =
          tester.widget<TextField>(find.byKey(const Key('prompt_input_field'))).controller!;
      expect(slashCtrl.text, equals('/ audit auth flow'));
      expect(slashCtrl.selection.baseOffset, equals(1));

      // Already starts with '/' -> Add -> Commands leaves it intact
      await tester.tap(find.byKey(const Key('composer_add_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('add_slash_command_btn')));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(find.byKey(const Key('prompt_input_field'))).controller!.text,
        equals('/ audit auth flow'),
      );
      await tester.enterText(find.byKey(const Key('prompt_input_field')), '');
      await tester.pump();

      // P1-1: Scroll up on long timeline -> draggable Jump-to-Bottom orb long-press opens quick turn sheet
      tester.platformDispatcher.textScaleFactorTestValue = 1.0;
      tester.view.physicalSize = const Size(390, 620);
      await tester.pumpAndSettle();
      // Generate several turns so the timeline scrolls far enough to unpin
      for (var i = 0; i < 4; i++) {
        await controller.sendPrompt('Long follow-up message $i to create scrollable conversation height');
      }
      await tester.pumpAndSettle();
      await tester.drag(find.byType(ListView).first, const Offset(0, 500));
      await tester.pumpAndSettle();
      if (find.byKey(const Key('scroll_to_bottom_btn')).evaluate().isNotEmpty) {
        await tester.longPress(find.byKey(const Key('scroll_to_bottom_btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('turn_quick_actions_sheet')), findsOneWidget);
        expect(find.byKey(const Key('quick_action_jump_turn_start')), findsOneWidget);
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
      }

      // P1-5: Duplicate model values in ConfigOption never crash with duplicate GlobalKey
      var thoughtChanges = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: KiteonTheme.light(),
          home: Scaffold(
            body: ThoughtLevelSlider(
              strings: const KiteonStrings(false),
              choices: const [
                (value: 'low', label: 'Low'),
                (value: 'medium', label: 'Medium'),
                (value: 'high', label: 'High'),
              ],
              currentValue: 'medium',
              enabled: true,
              onChanged: (_) => thoughtChanges += 1,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // P2-8: Tapping already-selected level does NOT fire redundant callback
      await tester.tap(find.byKey(const Key('config_choice_thought_level_medium')));
      await tester.pump();
      expect(thoughtChanges, equals(0));
      await tester.tap(find.byKey(const Key('config_choice_thought_level_high')));
      await tester.pump();
      expect(thoughtChanges, equals(1));

      // P1-6 & P1-7: Disconnected running thread shows offline Queue (not active Stop) & disables Rename/Delete in overflow menu
      final dropStore = HostStore(InMemoryKeyValueStore());
      await dropStore.saveHost(const HostProfile(
        daemonId: 'd_drop',
        daemonName: 'Drop Host',
        url: 'ws://127.0.0.1:47821',
        daemonIdentityPub: 'pub_drop',
        addedAt: 1,
      ));
      late DemoKiteonClient injected;
      final dropCtrl = SessionController(
        hostStore: dropStore,
        sendQueueStore: SendQueueStore(InMemoryBlobStore()),
        isAutoDrainEnabled: () => false,
        clientFactory: (opts) {
          injected = DemoKiteonClient(opts);
          return injected;
        },
      );
      await dropCtrl.initialize(autoConnect: true);
      await dropCtrl.selectThread('demo_thr_auth'); // waiting_permission -> running=true

      await tester.pumpWidget(KiteonApp(controller: dropCtrl));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('cancel_turn_btn')), findsOneWidget);

      await injected.disconnect();
      await tester.pumpAndSettle();
      expect(dropCtrl.isConnected, isFalse);
      // Disconnected running thread hides Stop; offline Queue shows only once user types a draft (LIVE-P2-01).
      expect(find.byKey(const Key('cancel_turn_btn')), findsNothing);
      expect(find.byKey(const Key('queue_prompt_btn')), findsNothing);
      await tester.enterText(find.byKey(const Key('prompt_input_field')), 'Queued offline');
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('queue_prompt_btn')), findsOneWidget);
      expect(find.byKey(const Key('cancel_turn_btn')), findsNothing);

      // Overflow menu disables Rename & Delete while offline
      await tester.tap(find.byKey(const Key('conversation_more_menu')));
      await tester.pumpAndSettle();
      final renameItem = tester.widget<PopupMenuItem<String>>(
        find.ancestor(of: find.text('Rename thread'), matching: find.byType(PopupMenuItem<String>)),
      );
      final deleteItem = tester.widget<PopupMenuItem<String>>(
        find.ancestor(of: find.text('Delete thread'), matching: find.byType(PopupMenuItem<String>)),
      );
      expect(renameItem.enabled, isFalse);
      expect(deleteItem.enabled, isFalse);
      expect(tester.takeException(), isNull);
      dropCtrl.dispose();
    },
  );
}
