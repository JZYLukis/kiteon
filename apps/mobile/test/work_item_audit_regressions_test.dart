import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/state/work_item_controller.dart';
import 'package:kiteon_mobile/ui/conversation_pane.dart';
import 'package:kiteon_mobile/ui/work_item_attachment_sheet.dart';
import 'package:kiteon_mobile/ui/work_item_decision_card.dart';
import 'package:kiteon_mobile/ui/work_item_detail_body.dart';
import 'package:kiteon_mobile/ui/work_item_detail_sheet.dart';

import 'work_item_test_support.dart';

void main() {
  const sEn = KiteonStrings(false);

  testWidgets('P0-1: 344x778 IME 340dp + Other expanded keeps Send in bounds',
      (tester) async {
    tester.view.physicalSize = const Size(344, 778);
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

    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: MediaQuery(
        data: const MediaQueryData(
          size: Size(344, 778),
          viewInsets: EdgeInsets.only(bottom: 340),
        ),
        child: Scaffold(
          body: WorkItemDetailSheet(
            controller: wiCtrl,
            workspaceId: 'ws_bot',
            strings: sEn,
            initialItemRef: '28',
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('work_item_opt_other')));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    final sendBtn = find.byKey(const Key('work_item_send_answer_btn'));
    expect(sendBtn, findsOneWidget);
    final rect = tester.getRect(sendBtn);
    expect(rect.bottom, lessThanOrEqualTo(778));
  });

  testWidgets('P0-2: capability gating hides plain comment & disables reply',
      (tester) async {
    final opts = await makeFakeClientOptions();
    final readOnlyDetail = WorkItemDetail(
      summary: makeItemDetail(activePrompt: makeSinglePrompt()).summary,
      links: const [],
      events: const [],
      activePrompt: makeSinglePrompt(),
      capabilities: const WorkItemCapabilities(
        canReplyToPrompt: false,
        supportsPlainComment: false,
      ),
    );
    final client = WorkItemFakeClient(
      opts,
      workItemsEnabled: true,
      initialDetail: readOnlyDetail,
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

    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(
        body: WorkItemDetailBody(
          controller: wiCtrl,
          strings: sEn,
          onBackToList: () {},
        ),
      ),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('work_item_opt_0_0')));
    await tester.pumpAndSettle();
    final btn = tester.widget<FilledButton>(
      find.byKey(const Key('work_item_send_answer_btn')),
    );
    expect(btn.onPressed, isNull);

    await tester.tap(find.byKey(const Key('work_item_not_now_btn')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('work_item_plain_comment_input')),
      findsNothing,
    );
  });

  testWidgets('P1-1: 5-question header has zero overflow at 344dp @ 1.35x & 300dp',
      (tester) async {
    final fiveQs = WorkItemDecisionPrompt(
      promptId: 'p5',
      createdAt: 1766000000000,
      questions: [
        for (var i = 1; i <= 5; i++)
          WorkItemDecisionQuestion(
            prompt: 'Q$i',
            options: const [WorkItemDecisionOption(label: 'Yes')],
          ),
      ],
    );
    final draft = WorkItemPromptDraft();

    for (final spec in const [(344.0, 1.35), (300.0, 1.0)]) {
      await tester.pumpWidget(MaterialApp(
        theme: buildKiteonTheme(Brightness.light),
        home: MediaQuery(
          data: MediaQueryData(
            size: Size(spec.$1, 700),
            textScaler: TextScaler.linear(spec.$2),
          ),
          child: Scaffold(
            body: WorkItemDecisionCard(
              itemId: 'itm_5',
              prompt: fiveQs,
              capabilities: const WorkItemCapabilities(canReplyToPrompt: true),
              draft: draft,
              strings: sEn,
              submitting: false,
              onDraftChanged: () {},
              onSubmit: () {},
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
  });

  test('P1-2 & P1-3: _detailEpoch guards stale reply & pagination catches errors',
      () async {
    final completer = Completer<WorkItemReplyResult>();
    final itemA = makeItemDetail(itemId: 'itm_A', number: 1, title: 'Item A',
        activePrompt: makeSinglePrompt(), earlierCursor: 'cur_1');
    final itemB = makeItemDetail(itemId: 'itm_B', number: 2, title: 'Item B');
    var failEarlier = true;

    final wiCtrl = WorkItemController(
      listWorkItemsFn: ({workspaceId, threadId, ownerId,
              needsAttentionOnly = false, closedCursor, closedOnly = false}) async =>
          WorkItemsListResult(supported: true, items: [itemA.summary, itemB.summary]),
      getWorkItemFn: ({required itemRef, workspaceId, threadId, ownerId,
              beforeCursor}) async {
        if (beforeCursor != null && failEarlier) {
          throw Exception('Network blip');
        }
        return itemRef == 'itm_A' ? itemA : itemB;
      },
      replyWorkItemFn: ({required itemId, required text, workspaceId, threadId,
              promptId, skippedIndices, plainComment = false, clientRequestId}) =>
          completer.future,
      readAttachmentFn: ({required itemId, required attachmentRef, required kind,
              workspaceId, threadId, offset, length}) async =>
          throw Exception('unused'),
      markOpenedFn: ({workspaceId, ownerId, seenEventId}) async => null,
    );
    addTearDown(wiCtrl.dispose);

    await wiCtrl.openItem(itemRef: 'itm_A', workspaceId: 'ws_bot');
    await wiCtrl.loadEarlierEvents();
    expect(wiCtrl.paginationError, contains('Network blip'));

    wiCtrl.draftFor('itm_A', 'e413').selectedOptionsByQuestion[0] = {0};
    final pendingReply = wiCtrl.submitPromptAnswer(
      itemId: 'itm_A',
      prompt: itemA.activePrompt!,
      workspaceId: 'ws_bot',
      conflictFallbackText: 'changed',
    );
    // User switches to Item B while reply for Item A is still in flight.
    await wiCtrl.openItem(itemRef: 'itm_B', workspaceId: 'ws_bot', force: true);
    completer.complete(WorkItemReplyResult(itemId: 'itm_A', detail: itemA));
    await pendingReply;

    expect(wiCtrl.activeDetail?.summary.itemId, 'itm_B');
    failEarlier = false;
  });

  testWidgets('P1-4: corrupt image bytes render graceful fallback with retry',
      (tester) async {
    final wiCtrl = WorkItemController(
      listWorkItemsFn: ({workspaceId, threadId, ownerId,
              needsAttentionOnly = false, closedCursor, closedOnly = false}) async =>
          const WorkItemsListResult(supported: true),
      getWorkItemFn: ({required itemRef, workspaceId, threadId, ownerId,
              beforeCursor}) async =>
          makeItemDetail(),
      replyWorkItemFn: ({required itemId, required text, workspaceId, threadId,
              promptId, skippedIndices, plainComment = false, clientRequestId}) async =>
          WorkItemReplyResult(itemId: itemId),
      readAttachmentFn: ({required itemId, required attachmentRef, required kind,
              workspaceId, threadId, offset, length}) async =>
          WorkItemAttachmentContent(
            ref: attachmentRef,
            kind: 'image',
            mimeType: 'image/svg+xml',
            base64: base64Encode(utf8.encode('<svg></svg>')),
          ),
      markOpenedFn: ({workspaceId, ownerId, seenEventId}) async => null,
    );
    addTearDown(wiCtrl.dispose);

    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(
        body: WorkItemAttachmentSheet(
          controller: wiCtrl,
          itemId: 'itm_28',
          attachment: const WorkItemAttachmentRef(
            ref: 'att/bad.svg',
            name: 'bad.svg',
            kind: 'image',
            mimeType: 'image/svg+xml',
          ),
          strings: sEn,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('work_item_image_retry_btn')), findsOneWidget);
    expect(find.textContaining('Unable to preview image'), findsOneWidget);
  });

  testWidgets('P1-5: non-assistant Orca worktree hides Items header button',
      (tester) async {
    final opts = await makeFakeClientOptions();
    final repoClient = _NonAssistantOrcaClient(opts);
    final ctrl = await connectFakeController(repoClient, selectThread: false);
    addTearDown(ctrl.dispose);
    await ctrl.selectThread('th_repo');

    final promptCtrl = TextEditingController();
    addTearDown(promptCtrl.dispose);
    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(
        body: ConversationPane(
          controller: ctrl,
          promptController: promptCtrl,
          strings: sEn,
          showBackButton: true,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('header_work_items_btn')), findsNothing);
    expect(tapMarkdownLink(tester, 'Item 28'), isTrue);
    await tester.pumpAndSettle();
    expect(repoClient.getWorkItemRefs, contains('28'));
  });
}

class _NonAssistantOrcaClient extends WorkItemFakeClient {
  _NonAssistantOrcaClient(super.options)
      : super(
          workItemsEnabled: true,
          botMessageText: 'See [Item 28](item:28) for context.',
        );

  static const _repoWs = WorkspaceDescriptor(
    workspaceId: 'ws_repo',
    title: 'Repo',
    cwd: '/repo/app',
    kind: 'worktree',
    category: 'project',
  );

  static const _repoThread = ThreadSummary(
    threadId: 'th_repo',
    title: 'Fix bug',
    cwd: '/repo/app',
    activeSegmentId: 'seg_r',
    status: 'idle',
    activeEngineId: 'orca',
    latestSeq: 1,
    createdAt: 1766000000000,
    updatedAt: 1766000000000,
    workspaceId: 'ws_repo',
    workspaceTitle: 'Repo',
    workspaceCategory: 'project',
  );

  @override
  Future<WorkspaceDirectorySnapshot> listWorkspaces() async =>
      const WorkspaceDirectorySnapshot(
        supported: true,
        projects: [],
        workspaces: [_repoWs],
      );

  @override
  Future<List<ThreadSummary>> listThreads() async => const [_repoThread];

  @override
  Future<SyncBatch> subscribeThread(String threadId,
          {int afterSeq = 0, String? syncEpoch}) async =>
      SyncBatch(
        threadId: threadId,
        thread: _repoThread,
        segments: const [
          EngineSegment(
            segmentId: 'seg_r',
            engineId: 'orca',
            engineSessionId: 's_r',
            cwd: '/repo/app',
            startedAt: 1766000000000,
          ),
        ],
        events: [
          EventRecord(
            seq: 1,
            ts: 1766000000000,
            threadId: threadId,
            segmentId: 'seg_r',
            kind: 'message_chunk',
            payload: {'text': botMessageText},
          ),
        ],
        latestSeq: 1,
        pendingPermissions: const [],
        config: const SessionConfigSnapshot(),
        syncEpoch: syncEpoch,
      );
}
