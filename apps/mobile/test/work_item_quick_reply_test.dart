import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/state/work_item_controller.dart';
import 'package:kiteon_mobile/ui/work_item_list_view.dart';
import 'package:kiteon_mobile/ui/work_item_quick_reply_chips.dart';

import 'work_item_test_support.dart';

WorkItemSummary _summaryWithPrompt(
  String id,
  int num,
  WorkItemDecisionPrompt? prompt, {
  String title = 'Quick reply check',
}) =>
    WorkItemSummary(
      itemId: id,
      number: num,
      ownerId: 'bot_1',
      workspaceId: 'ws_bot',
      title: title,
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
        item: _summaryWithPrompt('itm_28', 28, makeSinglePrompt()),
        capabilities: canReply,
      ),
      isTrue,
    );
    expect(
      WorkItemQuickReplyChips.supportsInlineChoices(
        item: _summaryWithPrompt('itm_28', 28, makeSinglePrompt()),
        capabilities: readOnly,
      ),
      isFalse,
    );
    expect(
      WorkItemQuickReplyChips.supportsInlineChoices(
        item: _summaryWithPrompt('itm_28', 28, makeMultiPrompt()),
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
          item: _summaryWithPrompt('itm_28', 28, makeSinglePrompt()),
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

  testWidgets('stale or changed-option prompt opens detail instead of replying',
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
          item: _summaryWithPrompt('itm_28', 28, makeSinglePrompt(promptId: 'e413')),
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

  testWidgets('P0-3: replying to #28 leaves #29 quick-reply chips intact',
      (tester) async {
    final item28 = _summaryWithPrompt(
      'itm_28',
      28,
      makeSinglePrompt(promptId: 'p28'),
      title: 'Item 28',
    );
    final item29 = _summaryWithPrompt(
      'itm_29',
      29,
      makeSinglePrompt(promptId: 'p29'),
      title: 'Item 29',
    );
    var replied28 = false;
    final repliedIds = <String>[];

    final wiCtrl = WorkItemController(
      listWorkItemsFn: ({
        workspaceId,
        threadId,
        ownerId,
        needsAttentionOnly = false,
        closedCursor,
        closedOnly = false,
      }) async =>
          WorkItemsListResult(
        supported: true,
        items: [if (!replied28) item28, item29],
        capabilities: const WorkItemCapabilities(canReplyToPrompt: true),
      ),
      getWorkItemFn: ({
        required itemRef,
        workspaceId,
        threadId,
        ownerId,
        beforeCursor,
      }) async =>
          makeItemDetail(
        itemId: itemRef,
        number: itemRef == 'itm_28' ? 28 : 29,
        activePrompt: makeSinglePrompt(
          promptId: itemRef == 'itm_28' ? 'p28' : 'p29',
        ),
      ),
      replyWorkItemFn: ({
        required itemId,
        required text,
        workspaceId,
        threadId,
        promptId,
        skippedIndices,
        plainComment = false,
        clientRequestId,
      }) async {
        repliedIds.add(itemId);
        if (itemId == 'itm_28') replied28 = true;
        return WorkItemReplyResult(itemId: itemId);
      },
      readAttachmentFn: ({
        required itemId,
        required attachmentRef,
        required kind,
        workspaceId,
        threadId,
        offset,
        length,
      }) async =>
          throw Exception('unused'),
      markOpenedFn: ({workspaceId, ownerId, seenEventId}) async => null,
    );
    addTearDown(wiCtrl.dispose);

    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(
        body: WorkItemListView(
          controller: wiCtrl,
          workspaceId: 'ws_bot',
          strings: sEn,
          onSelectItem: (_) {},
        ),
      ),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('work_item_quick_opt_28_0')));
    await tester.pumpAndSettle();

    expect(repliedIds, ['itm_28']);
    expect(find.byKey(const Key('work_item_quick_opt_29_0')), findsOneWidget);
    expect(find.textContaining('Replied'), findsNothing);

    await tester.tap(find.byKey(const Key('work_item_quick_opt_29_0')));
    await tester.pumpAndSettle();
    expect(repliedIds, ['itm_28', 'itm_29']);
  });

  testWidgets('P1-2: loadMoreClosed error renders inline above Load more button',
      (tester) async {
    final wiCtrl = WorkItemController(
      listWorkItemsFn: ({
        workspaceId,
        threadId,
        ownerId,
        needsAttentionOnly = false,
        closedCursor,
        closedOnly = false,
      }) async {
        if (closedOnly) throw Exception('Closed page failed');
        return WorkItemsListResult(
          supported: true,
          items: [
            makeItemDetail(
              itemId: 'itm_done',
              number: 10,
              title: 'Done item',
              status: WorkItemStatus.done,
            ).summary,
          ],
          nextClosedCursor: 'cur_next',
        );
      },
      getWorkItemFn: ({
        required itemRef,
        workspaceId,
        threadId,
        ownerId,
        beforeCursor,
      }) async =>
          makeItemDetail(),
      replyWorkItemFn: ({
        required itemId,
        required text,
        workspaceId,
        threadId,
        promptId,
        skippedIndices,
        plainComment = false,
        clientRequestId,
      }) async =>
          WorkItemReplyResult(itemId: itemId),
      readAttachmentFn: ({
        required itemId,
        required attachmentRef,
        required kind,
        workspaceId,
        threadId,
        offset,
        length,
      }) async =>
          throw Exception('unused'),
      markOpenedFn: ({workspaceId, ownerId, seenEventId}) async => null,
    );
    addTearDown(wiCtrl.dispose);

    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(
        body: WorkItemListView(
          controller: wiCtrl,
          workspaceId: 'ws_bot',
          strings: sEn,
          onSelectItem: (_) {},
        ),
      ),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('work_item_load_more_closed')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('work_item_load_more_error')), findsOneWidget);
    expect(find.textContaining('Closed page failed'), findsOneWidget);
  });
}
