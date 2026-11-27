import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/send_queue_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/ui/kiteon_app.dart';

void main() {
  testWidgets('Phase 3 Batch 2: create thread on chosen engine and hand off agy -> zcode mid-thread', (tester) async {
    tester.view.physicalSize = const Size(1000, 760);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final controller = SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
    addTearDown(controller.dispose);
    await controller.initialize();

    await tester.pumpWidget(KiteonApp(controller: controller));
    await tester.pumpAndSettle();

    // Enter Demo Mode (exposes agy + zcode engines)
    await tester.tap(find.byKey(const Key('enter_demo_btn')));
    await tester.pumpAndSettle();
    expect(controller.availableEngines.map((e) => e.id).toList(), equals(['agy', 'zcode']));

    // 1. Create a new thread explicitly choosing zcode in the New Thread dialog
    await tester.tap(find.byKey(const Key('create_thread_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('new_thread_engine_agy')), findsOneWidget);
    expect(find.byKey(const Key('new_thread_engine_zcode')), findsOneWidget);

    await tester.enterText(find.byKey(const Key('new_thread_cwd_field')), '/workspace/zcode-repo');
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
    expect(controller.activeTimeline?.config.currentModeId, equals('architect'));

    await tester.tap(find.byKey(const Key('engine_picker_btn')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('handoff_engine_agy')), findsOneWidget);
    expect(find.byKey(const Key('handoff_engine_zcode')), findsOneWidget);
    expect(find.byKey(const Key('handoff_context_switch')), findsOneWidget);

    await tester.enterText(find.byKey(const Key('handoff_note_field')), 'Focus on contrast tests');
    await tester.tap(find.byKey(const Key('confirm_handoff_btn')));
    await tester.pumpAndSettle();

    expect(controller.activeThread?.activeEngineId, equals('zcode'));
    expect(controller.activeTimeline?.config.currentModeId, equals('guarded'));
    expect(find.textContaining('Switched agy → zcode'), findsOneWidget);
    expect(find.textContaining('Context carried'), findsOneWidget);

    // 3. First prompt on zcode acknowledges carried handoff context once; second prompt does not
    await tester.enterText(find.byKey(const Key('prompt_input_field')), 'Run checks');
    await tester.tap(find.byKey(const Key('send_prompt_btn')));
    await tester.pumpAndSettle();

    final firstZcodeReply = controller.activeTimeline!.entries.last;
    expect(firstZcodeReply.text, contains('Continued from `agy`'));
    expect(firstZcodeReply.text, contains('Focus on contrast tests'));

    await tester.enterText(find.byKey(const Key('prompt_input_field')), 'Second turn');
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

  testWidgets('Phase 3 Batch 2: narrow 360dp @ 1.4x text scale has zero overflow in EN and ZH', (tester) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1.0;
    tester.platformDispatcher.textScaleFactorTestValue = 1.4;
    addTearDown(() {
      tester.platformDispatcher.clearTextScaleFactorTestValue();
      tester.view.reset();
    });

    final controller = SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
    addTearDown(controller.dispose);
    await controller.initialize();

    await tester.pumpWidget(KiteonApp(controller: controller));
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.byKey(const Key('enter_demo_btn')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.byKey(const Key('enter_demo_btn')));
    await tester.pumpAndSettle();

    // Open thread with diffs + mode + engine pill in EN
    await tester.tap(find.byKey(const Key('thread_row_demo_thr_ui')));
    await tester.pumpAndSettle();

    // Open handoff sheet in EN, confirm handoff, inspect divider
    await tester.tap(find.byKey(const Key('engine_picker_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm_handoff_btn')));
    await tester.pumpAndSettle();

    // Toggle to Simplified Chinese and scroll timeline to inspect handoff divider
    await tester.tap(find.byKey(const Key('locale_toggle_btn')));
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

  test('Phase 3 Batch 2 P1-4 regression: queued prompt auto-drains immediately after switchEngine completes', () async {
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
    expect(await controller.switchEngine('zcode', includeHandoffContext: true), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(queueStore.itemsFor('demo', 'demo_thr_ui'), isEmpty);
    final lastAssistant = controller.activeTimeline!.entries.last;
    expect(lastAssistant.text, contains('[zcode]'));
    expect(lastAssistant.text, contains('Drain me on zcode'));
    expect(lastAssistant.text, contains('Continued from `agy`'));
  });
}
