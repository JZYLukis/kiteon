import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/state/work_item_controller.dart';
import 'package:kiteon_mobile/ui/work_item_quick_reply_chips.dart';

import 'work_item_test_support.dart';

WorkItemSummary _summaryWithPrompt(WorkItemDecisionPrompt? prompt) =>
    WorkItemSummary(
      itemId: 'itm_28',
      number: 28,
      ownerId: 'bot_1',
      workspaceId: 'ws_bot',
      title: 'Quick reply check',
      status: WorkItemStatus.needsAttention,
      needsAttention: true,
      quickPrompt: prompt,
      version: 1,
      lastActivityAt: 1766000000000,
      createdAt: 1766000000000,
      updatedAt: 1766000000000,
    );

void main() {
  const sEn = KiteonStrings(false);

  test('supportsInlineChoices allows only single-question single-select', () {
    const canReply = WorkItemCapabilities(canReplyToPrompt: true);
    const readOnly = WorkItemCapabilities(canReplyToPrompt: false);

    expect(
      WorkItemQuickReplyChips.supportsInlineChoices(
        item: _summaryWithPrompt(makeSinglePrompt()),
        capabilities: canReply,
      ),
      isTrue,
    );
    expect(
      WorkItemQuickReplyChips.supportsInlineChoices(
        item: _summaryWithPrompt(makeSinglePrompt()),
        capabilities: readOnly,
      ),
      isFalse,
    );
    expect(
      WorkItemQuickReplyChips.supportsInlineChoices(
        item: _summaryWithPrompt(makeMultiPrompt()),
        capabilities: canReply,
      ),
      isFalse,
    );
  });

  testWidgets('quick chip re-checks freshness and sends deterministic reqId',
      (tester) async {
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

    WorkItemSummary? openedDetail;
    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(
        body: WorkItemQuickReplyChips(
          item: _summaryWithPrompt(makeSinglePrompt()),
          controller: wiCtrl,
          strings: sEn,
          capabilities: const WorkItemCapabilities(canReplyToPrompt: true),
          onOpenDetail: (item) => openedDetail = item,
        ),
      ),
    ));

    await tester.tap(find.byKey(const Key('work_item_quick_opt_28_0')));
    await tester.pumpAndSettle();

    expect(client.getWorkItemRefs, ['itm_28']);
    expect(client.replies.length, 1);
    expect(client.replies.first['text'], 'Ship Wave 1');
    expect(client.replies.first['clientRequestId'], 'needs-you:e413:0');
    expect(openedDetail, isNull);
  });

  testWidgets('stale prompt aborts quick submit and opens detail sheet',
      (tester) async {
    final opts = await makeFakeClientOptions();
    final client = WorkItemFakeClient(
      opts,
      workItemsEnabled: true,
      initialDetail: makeItemDetail(
        activePrompt: makeSinglePrompt(promptId: 'e999', question: 'Changed!'),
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

    WorkItemSummary? openedDetail;
    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(
        body: WorkItemQuickReplyChips(
          item: _summaryWithPrompt(makeSinglePrompt(promptId: 'e413')),
          controller: wiCtrl,
          strings: sEn,
          capabilities: const WorkItemCapabilities(canReplyToPrompt: true),
          onOpenDetail: (item) => openedDetail = item,
        ),
      ),
    ));

    await tester.tap(find.byKey(const Key('work_item_quick_opt_28_0')));
    await tester.pumpAndSettle();

    expect(client.replies, isEmpty);
    expect(openedDetail?.itemId, 'itm_28');
    expect(find.textContaining('showing latest prompt'), findsOneWidget);
  });
}
