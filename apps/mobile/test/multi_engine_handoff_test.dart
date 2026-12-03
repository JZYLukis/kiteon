import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/send_queue_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/state/ui_prefs.dart';
import 'package:kiteon_mobile/ui/conversation_pane.dart';
import 'package:kiteon_mobile/ui/kiteon_app.dart';
import 'package:kiteon_mobile/ui/session_controls_sheet.dart';

void main() {
  testWidgets(
      'Phase 3 Batch 2: create thread on chosen engine and hand off agy -> zcode mid-thread',
      (tester) async {
    tester.view.physicalSize = const Size(1000, 760);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final controller =
        SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
    addTearDown(controller.dispose);
    await controller.initialize();

    await tester.pumpWidget(KiteonApp(controller: controller));
    await tester.pumpAndSettle();

    // Enter Demo Mode (exposes agy + zcode engines)
    await tester.tap(find.byKey(const Key('enter_demo_btn')));
    await tester.pumpAndSettle();
    expect(controller.availableEngines.map((e) => e.id).toList(),
        equals(['agy', 'zcode']));

    // 1. Create a new thread explicitly choosing zcode in the New Thread dialog
    await tester.tap(find.byKey(const Key('create_thread_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('new_thread_engine_agy')), findsOneWidget);
    expect(find.byKey(const Key('new_thread_engine_zcode')), findsOneWidget);

    await tester.enterText(
        find.byKey(const Key('new_thread_cwd_field')), '/workspace/zcode-repo');
    await tester.tap(find.byKey(const Key('new_thread_engine_zcode')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm_create_thread_btn')));
    await tester.pumpAndSettle();

    expect(controller.activeThread?.activeEngineId, equals('zcode'));
    expect(controller.activeTimeline?.config.currentModeId, equals('guarded'));

    // 2. Select idle Demo Thread 2 (starts on agy) and hand off mid-thread to zcode with context + note
    await tester.tap(find.byKey(const Key('thread_row_demo_thr_ui')));
    await tester.pumpAndSettle();
    expect(controller.activeThread?.activeEngineId, equals('agy'));
    expect(
        controller.activeTimeline?.config.currentModeId, equals('architect'));

    await tester.tap(find.byKey(const Key('engine_picker_btn')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('handoff_engine_agy')), findsOneWidget);
    expect(find.byKey(const Key('handoff_engine_zcode')), findsOneWidget);
    expect(find.byKey(const Key('handoff_context_switch')), findsOneWidget);

    await tester.enterText(
        find.byKey(const Key('handoff_note_field')), 'Focus on contrast tests');
    await tester.tap(find.byKey(const Key('confirm_handoff_btn')));
    await tester.pumpAndSettle();

    expect(controller.activeThread?.activeEngineId, equals('zcode'));
    expect(controller.activeTimeline?.config.currentModeId, equals('guarded'));
    expect(find.textContaining('Switched agy → zcode'), findsOneWidget);
    expect(find.textContaining('Context carried'), findsOneWidget);

    // 3. First prompt on zcode acknowledges carried handoff context once; second prompt does not
    await tester.enterText(
        find.byKey(const Key('prompt_input_field')), 'Run checks');
    await tester.tap(find.byKey(const Key('send_prompt_btn')));
    await tester.pumpAndSettle();

    final firstZcodeReply = controller.activeTimeline!.entries.last;
    expect(firstZcodeReply.text, contains('Continued from `agy`'));
    expect(firstZcodeReply.text, contains('Focus on contrast tests'));

    await tester.enterText(
        find.byKey(const Key('prompt_input_field')), 'Second turn');
    await tester.tap(find.byKey(const Key('send_prompt_btn')));
    await tester.pumpAndSettle();

    final secondZcodeReply = controller.activeTimeline!.entries.last;
    expect(secondZcodeReply.text, isNot(contains('Continued from `agy`')));
    expect(secondZcodeReply.text, contains('[zcode]'));

    // 4. Switching engine while waiting_permission (Demo Thread 1) is blocked with polite notice
    await tester.tap(find.byKey(const Key('thread_row_demo_thr_auth')));
    await tester.pumpAndSettle();
    expect(controller.activeThread?.status, equals('waiting_permission'));

    await tester.tap(find.byKey(const Key('engine_picker_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('confirm_handoff_btn')), findsNothing);
    expect(find.textContaining('Wait for the current turn'), findsOneWidget);
  });

  testWidgets(
      'Phase 3 Batch 2: narrow 360dp @ 1.4x text scale has zero overflow in EN and ZH',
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
    final controller =
        SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
    addTearDown(controller.dispose);
    await controller.initialize();

    await tester.pumpWidget(KiteonApp(controller: controller, uiPrefs: prefs));
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.byKey(const Key('enter_demo_btn')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.byKey(const Key('enter_demo_btn')));
    await tester.pumpAndSettle();

    // Open thread with diffs + mode + engine switch icon in EN
    await tester.tap(find.byKey(const Key('thread_row_demo_thr_ui')));
    await tester.pumpAndSettle();

    // Open handoff sheet in EN, confirm handoff, inspect divider
    await tester.tap(find.byKey(const Key('engine_picker_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm_handoff_btn')));
    await tester.pumpAndSettle();

    // Switch to Simplified Chinese and scroll timeline to inspect handoff divider
    await prefs.setLocale(const Locale('zh', 'CN'));
    await tester.pumpAndSettle();
    expect(controller.activeThread?.activeEngineId, equals('zcode'));
    await tester.scrollUntilVisible(
      find.textContaining('已交接 agy → zcode'),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.textContaining('已交接 agy → zcode'), findsOneWidget);

    await tester.tap(find.byKey(const Key('engine_picker_btn')));
    await tester.pumpAndSettle();
    expect(find.text('切换当前会话引擎'), findsOneWidget);

    expect(tester.takeException(), isNull);
  });

  test(
      'Phase 3 Batch 2 P1-4 regression: queued prompt auto-drains immediately after switchEngine completes',
      () async {
    final queueStore = SendQueueStore(InMemoryBlobStore());
    final controller = SessionController(
      hostStore: HostStore(InMemoryKeyValueStore()),
      sendQueueStore: queueStore,
      isAutoDrainEnabled: () => true,
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    expect(await controller.enterDemoMode(), isTrue);

    await controller.selectThread('demo_thr_ui');
    expect(controller.activeThread?.activeEngineId, equals('agy'));

    // Enqueue a prompt directly in the queue store (simulating an already-queued item before handoff)
    final queued = await controller.enqueuePrompt('Drain me on zcode');
    expect(queued, isNotNull);
    expect(queueStore.itemsFor('demo', 'demo_thr_ui'), hasLength(1));

    // Switch engine to zcode -> after switch completes and clears _switchingEngine, queue drains onto zcode!
    expect(await controller.switchEngine('zcode', includeHandoffContext: true),
        isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(queueStore.itemsFor('demo', 'demo_thr_ui'), isEmpty);
    final lastAssistant = controller.activeTimeline!.entries.last;
    expect(lastAssistant.text, contains('[zcode]'));
    expect(lastAssistant.text, contains('Drain me on zcode'));
    expect(lastAssistant.text, contains('Continued from `agy`'));
  });

  testWidgets(
      'Engine + model one-step selection: New Thread, Switch Engine, last-used memory, and composer model short-name chip',
      (tester) async {
    tester.view.physicalSize = const Size(400, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final controller =
        SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
    addTearDown(controller.dispose);
    await controller.initialize();

    await tester.pumpWidget(KiteonApp(controller: controller));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('enter_demo_btn')));
    await tester.pumpAndSettle();

    // 1. New Thread dialog: pick zcode + non-default model (moonshot-kimi/kimi-k3) in one step
    await tester.tap(find.byKey(const Key('create_thread_btn')));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.byKey(const Key('new_thread_cwd_field')), '/workspace/model-test');
    await tester.tap(find.byKey(const Key('new_thread_engine_zcode')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('new_thread_model_bigmodel/glm-5.4')),
        findsOneWidget);
    expect(find.byKey(const Key('new_thread_model_moonshot-kimi/kimi-k3')),
        findsOneWidget);

    await tester
        .tap(find.byKey(const Key('new_thread_model_moonshot-kimi/kimi-k3')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm_create_thread_btn')));
    await tester.pumpAndSettle();

    expect(controller.activeThread?.activeEngineId, equals('zcode'));
    expect(controller.activeTimeline?.config.currentModelId,
        equals('moonshot-kimi/kimi-k3'));
    // Composer area displays short model name ("Kimi K3") and opens Session Controls when tapped
    expect(find.byKey(const Key('composer_model_chip')), findsOneWidget);
    expect(
        find.descendant(
            of: find.byKey(const Key('composer_model_chip')),
            matching: find.text('Kimi K3')),
        findsOneWidget);

    await tester.tap(find.byKey(const Key('composer_model_chip')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('session_context_usage_card')), findsOneWidget);
    Navigator.of(
            tester.element(find.byKey(const Key('session_context_usage_card'))))
        .pop();
    await tester.pumpAndSettle();

    // 2. Navigate back to an agy thread and open Switch Engine sheet -> zcode remembers last-used Kimi K3!
    await tester.tap(find.byKey(const Key('back_to_threads_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('thread_row_demo_thr_ui')));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
          of: find.byKey(const Key('composer_model_chip')),
          matching: find.text('Gemini 2.5 Pro')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const Key('engine_picker_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('handoff_model_moonshot-kimi/kimi-k3')),
        findsOneWidget);
    expect(find.text('Last used'), findsOneWidget);

    // Switch in one step to zcode + bigmodel/glm-5.4
    await tester.tap(find.byKey(const Key('handoff_model_bigmodel/glm-5.4')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm_handoff_btn')));
    await tester.pumpAndSettle();

    expect(controller.activeThread?.activeEngineId, equals('zcode'));
    expect(controller.activeTimeline?.config.currentModelId,
        equals('bigmodel/glm-5.4'));
    expect(
      find.descendant(
          of: find.byKey(const Key('composer_model_chip')),
          matching: find.text('GLM-5.4')),
      findsOneWidget,
    );

    // 3. Flash audit P3 regression: disconnecting while Switch Engine sheet is open disables confirm & hides refresh
    await tester.tap(find.byKey(const Key('engine_picker_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('handoff_refresh_models_btn')), findsOneWidget);
    await controller.disconnect();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('handoff_refresh_models_btn')), findsNothing);
    final confirmBtn = tester
        .widget<FilledButton>(find.byKey(const Key('confirm_handoff_btn')));
    expect(confirmBtn.onPressed, isNull);
    expect(tester.takeException(), isNull);
  });

  test(
      'Live E2E Polish #4 regression: formatShortModelName handles nested parens and preserves variant/tier suffixes',
      () {
    const modelOpt = ConfigOption(
      id: 'model',
      name: 'Model',
      category: 'model',
      currentValue: 'opencode/deepseek-v4.1-flash',
      options: [
        ConfigOptionValue(
          value: 'opencode/deepseek-v4.1-flash',
          name: 'deepseek-v4.1-flash (OpenCode Go (Chat))',
        ),
        ConfigOptionValue(
          value: 'moonshot-kimi/kimi-k3.1-pro-highspeed',
          name: 'kimi-k3.1-pro-highspeed (Kimi)',
        ),
        ConfigOptionValue(
          value: 'gemini-pro-orchestrator-neon',
          name: 'Orchestrator (Neon)',
        ),
        ConfigOptionValue(
          value: 'gpt-oss-120b-medium',
          name: 'GPT-OSS 120B (Medium)',
        ),
        ConfigOptionValue(
          value: 'provider/reasoning-m1',
          name: 'Reasoning M1 (High)',
        ),
      ],
    );

    expect(formatShortModelName('opencode/deepseek-v4.1-flash', [modelOpt]),
        equals('deepseek-v4.1-flash'));
    expect(
      formatShortModelName('moonshot-kimi/kimi-k3.1-pro-highspeed', [modelOpt]),
      equals('kimi-k3.1-pro-highspeed'),
    );
    expect(formatShortModelName('gemini-pro-orchestrator-neon', [modelOpt]),
        equals('Orchestrator (Neon)'));
    expect(formatShortModelName('gpt-oss-120b-medium', [modelOpt]),
        equals('GPT-OSS 120B (Medium)'));
    expect(formatShortModelName('provider/reasoning-m1', [modelOpt]),
        equals('Reasoning M1 (High)'));
  });

  testWidgets(
      'Live E2E Polish #1/#2/#5/#6 regressions: compact tablet host pill & dialog, deduplicated diff locations, and sheet unfocus',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final controller =
        SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
    addTearDown(controller.dispose);
    await controller.initialize();

    await tester.pumpWidget(KiteonApp(controller: controller));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('enter_demo_btn')));
    await tester.pumpAndSettle();

    // Polish #2: Top AppBar Host Switcher Pill must stay compact on wide tablet (never stretch full AppBar width)
    final pillSize = tester.getSize(find.byKey(const Key('host_switcher_btn')));
    expect(pillSize.width, lessThanOrEqualTo(360));
    expect(pillSize.width, lessThan(400));

    // Polish #1: New Thread dialog must stay compact on wide tablet and NOT auto-focus cwd field
    await tester.tap(find.byKey(const Key('create_thread_btn')));
    await tester.pumpAndSettle();
    final dialogWidth =
        tester.getSize(find.byKey(const Key('new_thread_cwd_field'))).width;
    expect(dialogWidth, lessThanOrEqualTo(520));
    final cwdField =
        tester.widget<TextField>(find.byKey(const Key('new_thread_cwd_field')));
    expect(cwdField.autofocus, isFalse);
    Navigator.of(tester.element(find.byKey(const Key('new_thread_cwd_field'))))
        .pop();
    await tester.pumpAndSettle();

    // Polish #5: Permission banner deduplicates location paths already rendered inside InlineDiffPreview
    await tester.tap(find.byKey(const Key('thread_row_demo_thr_auth')));
    await tester.pumpAndSettle();
    expect(
        find.byKey(const Key('permission_banner_demo_perm_1')), findsOneWidget);
    expect(find.byKey(const Key('permission_locations_demo_perm_1')),
        findsNothing);
    expect(find.byKey(const Key('open_full_diff_src/auth/pkce.ts')),
        findsOneWidget);

    // Polish #6: Opening Engine Handoff sheet unfocuses prompt_input_field so closing does not re-focus it
    await tester.tap(find.byKey(const Key('thread_row_demo_thr_ui')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('prompt_input_field')));
    await tester.pumpAndSettle();
    final promptField =
        tester.widget<TextField>(find.byKey(const Key('prompt_input_field')));
    expect(promptField.focusNode?.hasFocus, isTrue);

    await tester.tap(find.byKey(const Key('engine_picker_btn')));
    await tester.pumpAndSettle();
    Navigator.of(tester.element(find.byKey(const Key('confirm_handoff_btn'))))
        .pop();
    await tester.pumpAndSettle();
    expect(promptField.focusNode?.hasFocus, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Real-phone polish regressions: retry scanned QR without leaking token, deduplicated tool-card diff locations & header running pulse',
      (tester) async {
    // 1. Shared path deduplication strips leading `./` and keeps distinct relative sibling files
    expect(
      filterLocationsNotCoveredByDiffs(
        [
          '/workspace/app/src/calc.js',
          './src/calc.js',
          'other/calc.js',
          '/workspace/app/src/other.js'
        ],
        const [DiffContent(path: 'src/calc.js', oldText: 'a', newText: 'b')],
      ),
      equals(['other/calc.js', '/workspace/app/src/other.js']),
    );

    // 2. Expanding the compact tool summary hides duplicate locations covered by InlineDiffPreview
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final demoCtrl =
        SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
    addTearDown(demoCtrl.dispose);
    await demoCtrl.initialize();

    await tester.pumpWidget(KiteonApp(controller: demoCtrl));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('enter_demo_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('thread_row_demo_thr_ui')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('open_full_diff_lib/core/theme.dart')),
        findsNothing);
    await tester.tap(find.byKey(const Key('tool_row_tc_demo_theme')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('tool_locations_tc_demo_theme')), findsNothing);
    expect(find.byKey(const Key('open_full_diff_lib/core/theme.dart')),
        findsOneWidget);

    // 3. Failed QR scan offers one-tap Retry Scanned QR button while keeping raw pairing token out of visible TextField
    var pairAttempts = 0;
    final qrCtrl = SessionController(
      hostStore: HostStore(InMemoryKeyValueStore()),
      clientFactory: (_) => throw StateError('Simulated LAN timeout'),
    );
    addTearDown(qrCtrl.dispose);
    await qrCtrl.initialize();
    final dpk = toBase64Url(randomBytes(32));
    final tok = toBase64Url(randomBytes(32));
    final validScannedUri =
        'kiteon://pair?v=1&url=ws%3A%2F%2F192.168.1.99%3A8765%2Fws&dpk=$dpk&tok=$tok&name=Desktop';

    await tester.pumpWidget(
      KiteonApp(
        controller: qrCtrl,
        qrScannerSurfaceBuilder: (ctx, onDetect) => Center(
          child: ElevatedButton(
            key: const Key('fake_qr_emit_btn'),
            onPressed: () {
              pairAttempts++;
              onDetect(validScannedUri);
            },
            child: const Text('Emit QR'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('scan_qr_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('fake_qr_emit_btn')));
    await tester.pumpAndSettle();

    expect(pairAttempts, equals(1));
    expect(find.byKey(const Key('pairing_error_text')), findsOneWidget);
    expect(find.byKey(const Key('retry_scanned_qr_btn')), findsOneWidget);
    expect(find.byKey(const Key('pairing_uri_field')), findsNothing);

    // Tapping Retry Scanned QR retries cleanly without re-scanning; typing manually clears the retry button
    await tester.tap(find.byKey(const Key('retry_scanned_qr_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('retry_scanned_qr_btn')), findsOneWidget);

    await tester.tap(find.byKey(const Key('toggle_manual_uri_btn')));
    await tester.pumpAndSettle();
    final uriField =
        tester.widget<TextField>(find.byKey(const Key('pairing_uri_field')));
    expect(uriField.controller?.text ?? '', isEmpty,
        reason: 'One-time token must never leak into visible TextField');

    await tester.enterText(
        find.byKey(const Key('pairing_uri_field')), 'kiteon://pair');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('retry_scanned_qr_btn')), findsNothing);

    // 4. Flash review P1: non-retryable INVALID_PAIRING_TOKEN must NOT retain token or offer retry button
    final invalidTokCtrl = SessionController(
      hostStore: HostStore(InMemoryKeyValueStore()),
      clientFactory: (_) => throw KiteonClientException('Expired token',
          code: 'INVALID_PAIRING_TOKEN'),
    );
    addTearDown(invalidTokCtrl.dispose);
    await invalidTokCtrl.initialize();
    await tester.pumpWidget(
      KiteonApp(
        controller: invalidTokCtrl,
        qrScannerSurfaceBuilder: (ctx, onDetect) => Center(
          child: ElevatedButton(
            key: const Key('fake_qr_invalid_tok_btn'),
            onPressed: () => onDetect(validScannedUri),
            child: const Text('Emit Expired QR'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('scan_qr_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('fake_qr_invalid_tok_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('pairing_error_text')), findsOneWidget);
    expect(find.byKey(const Key('retry_scanned_qr_btn')), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
