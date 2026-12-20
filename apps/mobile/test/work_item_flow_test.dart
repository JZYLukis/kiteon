import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/state/work_item_controller.dart';
import 'package:kiteon_mobile/ui/conversation_pane.dart';
import 'package:kiteon_mobile/ui/task_home_shell.dart';
import 'package:kiteon_mobile/ui/work_item_detail_body.dart';

import 'work_item_test_support.dart';

Widget _app(Widget child, {Brightness brightness = Brightness.light}) =>
    MaterialApp(
      theme: buildKiteonTheme(brightness),
      home: Scaffold(body: child),
    );

void main() {
  const sEn = KiteonStrings(false);
  const sZh = KiteonStrings(true);

  testWidgets('tapping item:28 opens detail body without linkCopied snackbar',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final opts = await makeFakeClientOptions();
    final client = WorkItemFakeClient(opts, workItemsEnabled: true);
    final ctrl = await connectFakeController(client);
    addTearDown(ctrl.dispose);

    final promptCtrl = TextEditingController();
    addTearDown(promptCtrl.dispose);

    await tester.pumpWidget(_app(
      ConversationPane(
        controller: ctrl,
        promptController: promptCtrl,
        strings: sEn,
        showBackButton: true,
      ),
    ));
    await tester.pumpAndSettle();

    expect(tapMarkdownLink(tester, 'Phase 3 验收'), isTrue);
    await tester.pumpAndSettle();

    expect(client.getWorkItemRefs, contains('28'));
    expect(find.byKey(const Key('work_item_detail_body')), findsOneWidget);
    expect(find.textContaining('Copied link'), findsNothing);
    expect(find.byKey(const Key('work_item_decision_card')), findsOneWidget);
  });

  testWidgets('decision card uses select-then-submit with idempotent requestId',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final opts = await makeFakeClientOptions();
    final client = WorkItemFakeClient(opts, workItemsEnabled: true);
    final wiCtrl = WorkItemController(
      listWorkItemsFn: client.listWorkItems,
      getWorkItemFn: client.getWorkItem,
      replyWorkItemFn: client.replyWorkItem,
      readAttachmentFn: client.readWorkItemAttachment,
      markOpenedFn: client.markWorkItemsOpened,
    );
    addTearDown(wiCtrl.dispose);
    addTearDown(client.dispose);

    await wiCtrl.openItem(itemRef: '28', workspaceId: 'ws_bot');
    await tester.pumpWidget(_app(
      WorkItemDetailBody(
        controller: wiCtrl,
        strings: sEn,
        onBackToList: () {},
      ),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('work_item_opt_0_0')));
    await tester.pumpAndSettle();
    expect(client.replies, isEmpty);

    await tester.tap(find.byKey(const Key('work_item_send_answer_btn')));
    await tester.pumpAndSettle();

    expect(client.replies.length, 1);
    final sent = client.replies.first;
    expect(sent['text'], 'Ship Wave 1');
    expect(sent['promptId'], 'e413');
    expect(sent['plainComment'], false);
    expect((sent['clientRequestId'] as String?)?.isNotEmpty, true);
  });

  testWidgets(
      'multi-question stepper, skip, Other text, Not now collapse, and plain comment',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final opts = await makeFakeClientOptions();
    final client = WorkItemFakeClient(
      opts,
      workItemsEnabled: true,
      initialDetail: makeItemDetail(activePrompt: makeMultiPrompt()),
    );
    final wiCtrl = WorkItemController(
      listWorkItemsFn: client.listWorkItems,
      getWorkItemFn: client.getWorkItem,
      replyWorkItemFn: client.replyWorkItem,
      readAttachmentFn: client.readWorkItemAttachment,
      markOpenedFn: client.markWorkItemsOpened,
    );
    addTearDown(wiCtrl.dispose);
    addTearDown(client.dispose);

    await wiCtrl.openItem(itemRef: '28', workspaceId: 'ws_bot');
    await tester.pumpWidget(_app(
      WorkItemDetailBody(
        controller: wiCtrl,
        strings: sZh,
        onBackToList: () {},
      ),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('work_item_not_now_btn')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('work_item_prompt_collapsed_strip')),
      findsOneWidget,
    );
    await tester.enterText(
      find.byKey(const Key('work_item_plain_comment_input')),
      'Quick question first',
    );
    await tester.tap(find.byKey(const Key('work_item_send_comment_btn')));
    await tester.pumpAndSettle();
    expect(client.replies.last['plainComment'], true);
    expect(client.replies.last['promptId'], isNull);

    await tester.tap(find.byKey(const Key('work_item_prompt_collapsed_strip')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('work_item_skip_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('work_item_opt_other')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('work_item_other_input')),
      'Gradual 10%',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('work_item_send_answer_btn')));
    await tester.pumpAndSettle();

    expect(client.replies.last['text'], 'Rollout → Gradual 10%');
    expect(client.replies.last['skippedIndices'], [0]);
    expect(client.replies.last['promptId'], 'e500');
  });

  testWidgets('WORK_ITEM_CHANGED reloads latest prompt and shows conflict banner',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final opts = await makeFakeClientOptions();
    final client = WorkItemFakeClient(opts, workItemsEnabled: true)
      ..throwConflictOnNextReply = true
      ..conflictReloadDetail = makeItemDetail(
        activePrompt: makeSinglePrompt(
          promptId: 'e999',
          question: 'Updated question from agent?',
        ),
      );
    final wiCtrl = WorkItemController(
      listWorkItemsFn: client.listWorkItems,
      getWorkItemFn: client.getWorkItem,
      replyWorkItemFn: client.replyWorkItem,
      readAttachmentFn: client.readWorkItemAttachment,
      markOpenedFn: client.markWorkItemsOpened,
    );
    addTearDown(wiCtrl.dispose);
    addTearDown(client.dispose);

    await wiCtrl.openItem(itemRef: '28', workspaceId: 'ws_bot');
    await tester.pumpWidget(_app(
      WorkItemDetailBody(
        controller: wiCtrl,
        strings: sEn,
        onBackToList: () {},
      ),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('work_item_opt_0_0')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('work_item_send_answer_btn')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('work_item_conflict_banner')), findsOneWidget);
    expect(find.text('Updated question from agent?'), findsOneWidget);
  });

  testWidgets('clicking attachment chip opens read-only Markdown preview sheet',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final opts = await makeFakeClientOptions();
    final client = WorkItemFakeClient(opts, workItemsEnabled: true);
    final wiCtrl = WorkItemController(
      listWorkItemsFn: client.listWorkItems,
      getWorkItemFn: client.getWorkItem,
      replyWorkItemFn: client.replyWorkItem,
      readAttachmentFn: client.readWorkItemAttachment,
      markOpenedFn: client.markWorkItemsOpened,
    );
    addTearDown(wiCtrl.dispose);
    addTearDown(client.dispose);

    await wiCtrl.openItem(itemRef: '28', workspaceId: 'ws_bot');
    await tester.pumpWidget(_app(
      WorkItemDetailBody(
        controller: wiCtrl,
        strings: sEn,
        onBackToList: () {},
      ),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('work_item_att_phase3-audit.md')));
    await tester.pumpAndSettle();

    expect(client.readAttachmentRefs, contains('att/phase3-audit.md'));
    expect(find.byKey(const Key('work_item_attachment_sheet')), findsOneWidget);
    expect(find.textContaining('Audit Report'), findsOneWidget);
  });

  testWidgets('live workItemsUpdates refreshes header badge, banner, and home',
      (tester) async {
    tester.view.physicalSize = const Size(711, 770);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final opts = await makeFakeClientOptions();
    final client = WorkItemFakeClient(opts, workItemsEnabled: true);
    final ctrl = await connectFakeController(client);
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(_app(
      TaskHomeShell(controller: ctrl, strings: sEn),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('work_item_banner')), findsNothing);
    client.emitAttention({'ws_bot': 2});
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('work_item_banner')), findsOneWidget);
    expect(find.byKey(const Key('header_work_items_btn')), findsOneWidget);
    expect(find.textContaining('2 need attention'), findsOneWidget);
  });
}
